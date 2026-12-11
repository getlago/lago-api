# frozen_string_literal: true

module CatalogWallets
  # Pays an invoice's contract fees from the contract wallets of one tax stage, as v1's
  # Credits::AppliedPrepaidCreditsService pays from v1 wallets: it records the credit on the fees and the
  # invoice, and the caller lowers the invoice's total. Called at finalization only, never on a draft.
  class PayInvoiceService < BaseService
    Result = BaseResult[:prepaid_credit_amount_cents]

    STAGE_COLUMNS = {
      CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_consumption] => {
        fee: :precise_wallet_coverage_after_tax_amount_cents,
        invoice: :prepaid_credit_after_tax_amount_cents
      }
    }.freeze

    def initialize(invoice:, tax_application:)
      @invoice = invoice
      @tax_application = tax_application
      super

      raise ArgumentError, "Unsupported tax_application: #{tax_application}" unless STAGE_COLUMNS.key?(tax_application)
    end

    def call
      result.prepaid_credit_amount_cents = 0
      return result unless invoice.organization.catalog_wallets_enabled?
      return result unless invoice.total_amount_cents.positive?
      return result if fee_inputs.empty?
      return result unless contract_wallets?

      ActiveRecord::Base.transaction do
        # Entries are picked by what they have left, so the pick and the debits share the ledger's lock.
        Customers::LockService.call(customer_id: invoice.customer_id, scope: :catalog_wallet) do
          record_coverage(earlier_debits.presence || spend)
        end
      end

      result
    end

    private

    attr_reader :invoice, :tax_application

    def fee_inputs
      @fee_inputs ||= invoice.fees.filter_map do |fee|
        started_at = Time.zone.parse(fee.properties["from_datetime"].to_s)
        next unless started_at

        SpendingRules::FeeInput.new(fee:, window_started_at: window_started_at(fee, started_at))
      end
    end

    # The termination rule reads the billing window the invoice pays, which a rate change splits into several
    # fees. Without a linked operation (an instant invoice, or one finalized as it is billed), the fee's own start
    # stands: termination already ends every segment billed then at the contract's end.
    def window_started_at(fee, started_at)
      operation = billing_operations.fetch(fee.contract_rate_card_id, []).find do
        it.coverage_started_at <= started_at && started_at < it.coverage_ended_at
      end
      operation&.coverage_started_at || started_at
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

    def billing_operations
      @billing_operations ||= invoice.billing_operations.group_by(&:contract_rate_card_id)
    end

    # A retried finalization finds its first debits, since the entries they spent have nothing left to pick again.
    def earlier_debits
      CatalogWalletTransaction.outbound.invoice_application.where(invoice:)
        .joins(:catalog_wallet).where(catalog_wallets: {tax_application:})
        .to_a
    end

    def spend
      SpendingRules::ComputeService.call!(fee_inputs:, tax_application:).wallet_spends.map { debit(it) }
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
