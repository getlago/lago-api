# frozen_string_literal: true

module CatalogWallets
  # Pays an invoice's contract fees from the contract wallets of one tax stage, as v1's
  # Credits::AppliedPrepaidCreditsService pays from v1 wallets: it records the credit on the fees and the
  # invoice, and the caller lowers the invoice's total. Called at finalization only, never on a draft.
  class PayInvoiceService < BaseService
    Result = BaseResult[:prepaid_credit_amount_cents]

    STAGE_COLUMNS = {
      CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase] => {
        fee: :precise_wallet_coverage_before_tax_amount_cents,
        invoice: :prepaid_credit_before_tax_amount_cents
      },
      CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_consumption] => {
        fee: :precise_wallet_coverage_after_tax_amount_cents,
        invoice: :prepaid_credit_after_tax_amount_cents
      }
    }.freeze

    def initialize(invoice:, tax_application:, full_coverage_only: false)
      @invoice = invoice
      @tax_application = tax_application
      @full_coverage_only = full_coverage_only
      super

      raise ArgumentError, "Unsupported tax_application: #{tax_application}" unless STAGE_COLUMNS.key?(tax_application)
    end

    def call
      result.prepaid_credit_amount_cents = 0
      return result unless invoice.organization.catalog_wallets_enabled?
      # Before tax the invoice has no total yet. SpendingRules caps the payment at the fees' subtotals.
      return result if tax_application == CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_consumption] && !invoice.total_amount_cents.positive?
      return result if fee_inputs.empty?
      return result unless contract_wallets?

      ActiveRecord::Base.transaction do
        # Other invoices take the credit-note lock before paying after tax. Keep that order
        # when this invoice also needs the wallet lock before applying credit notes.
        if tax_application == CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase]
          Customers::LockService.call!(customer_id: invoice.customer_id, scope: :credit_note) { nil }
        end

        # Entries are picked by what they have left, so the pick and the debits share the ledger's lock.
        Customers::LockService.call(customer_id: invoice.customer_id, scope: :catalog_wallet) do
          record_coverage(earlier_debits.presence || spend)
        end
      end

      result
    end

    private

    attr_reader :invoice, :tax_application, :full_coverage_only

    # A periodic fee carries no window, as billing starts none after the contract's end. A fee priced from an event
    # keeps its own start: the event can come after the end, before the contract is terminated.
    def fee_inputs
      @fee_inputs ||= invoice.fees.map { SpendingRules::FeeInput.new(fee: it, window_started_at: event_window_started_at(it)) }
    end

    def event_window_started_at(fee)
      Time.zone.parse(fee.properties["from_datetime"].to_s) if fee.pay_in_advance_event_transaction_id
    end

    # Checked before the lock, as v1 does, since most contract customers have none. A terminated or deleted wallet
    # counts, so a retry still finds what it paid.
    def contract_wallets?
      CatalogWallet.with_discarded.where(
        organization_id: invoice.organization_id,
        customer_id: invoice.customer_id,
        contract_id: fee_inputs.filter_map { it.fee.contract_id },
        tax_application:
      ).exists?
    end

    # A retried finalization finds its first debits, since the entries they spent have nothing left to pick again.
    def earlier_debits
      CatalogWalletTransaction.outbound.invoice_application.where(invoice:)
        .joins(:catalog_wallet).where(catalog_wallets: {tax_application:})
        .to_a
    end

    def spend
      spends = SpendingRules::ComputeService.call!(fee_inputs:, tax_application:).wallet_spends
      # A partial payment waits for the tax job, which must be able to roll it back.
      if full_coverage_only && spends.sum(&:amount_cents) != fee_inputs.sum { it.fee.sub_total_excluding_taxes_amount_cents }
        return []
      end

      spends.map { debit(it) }
    end

    def debit(wallet_spend)
      Ledger::DebitService.call!(
        wallet: wallet_spend.wallet,
        reason: :invoice_application,
        consumptions: wallet_spend.consumptions,
        invoice:
      ).wallet_transaction
    end

    def record_coverage(debits)
      coverage = CatalogWalletConsumption.where(outbound_transaction: debits).group(:fee_id).sum(:credit_amount_cents)

      fee_inputs.each do |input|
        cents = coverage.fetch(input.fee.id, 0)
        input.fee.update!(columns[:fee] => cents) if cents.positive?
      end

      result.prepaid_credit_amount_cents = coverage.values.sum
      invoice[columns[:invoice]] = result.prepaid_credit_amount_cents
    end

    def columns
      STAGE_COLUMNS.fetch(tax_application)
    end
  end
end
