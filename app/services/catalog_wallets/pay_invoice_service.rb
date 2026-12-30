# frozen_string_literal: true

module CatalogWallets
  # At finalization, record one stage's credit on the fees and invoice. ComputeAmountsFromFees
  # deducts before-tax credit from the subtotal, so the caller deducts only after-tax credit from the total.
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
      # A retry must find a previous debit even if the wallet has since been deleted.
      return result unless contract_wallets.with_discarded.where(tax_application:).exists?

      ActiveRecord::Base.transaction do
        # Other invoices take the credit-note lock before paying after tax. Keep that order
        # when this invoice also needs the wallet lock before applying credit notes.
        if tax_application == CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase]
          # PostgreSQL holds the credit-note lock until the surrounding transaction ends, even after this block returns.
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

    def fee_inputs
      @fee_inputs ||= invoice.fees.map { SpendingRules::FeeInput.from_invoiced_fee(it) }
    end

    def contract_wallets
      @contract_wallets ||= CatalogWallet.where(
        organization_id: invoice.organization_id,
        customer_id: invoice.customer_id,
        contract_id: fee_inputs.filter_map { it.fee.contract_id }
      )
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

      lock_wallets_for_payment(spends) if spends.any?
      spends.map { debit(it) }
    end

    # Tax deletion locks wallets by ID. Both payment stages share a transaction, so the first
    # must also lock wallets that could pay the remainder after tax.
    def lock_wallets_for_payment(spends)
      before_tax = tax_application == CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase]
      return if spends.one? && !before_tax

      wallets = contract_wallets.where(id: spends.map { it.wallet.id })
      if before_tax
        after_tax = contract_wallets.not_terminated.where(tax_application: :tax_on_consumption)
        spendable = CatalogWalletTransaction.spendable.where(organization_id: invoice.organization_id, catalog_wallet_id: after_tax.select(:id))
        wallets = wallets.or(after_tax.where(id: spendable.select(:catalog_wallet_id)))
      end

      wallets.order(:id).lock("FOR NO KEY UPDATE").pluck(:id)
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
