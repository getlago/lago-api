# frozen_string_literal: true

module CatalogWallets
  class PayInvoiceAfterTaxService < BaseService
    Result = BaseResult[:prepaid_credit_amount_cents, :wallet_transactions]

    def initialize(invoice:, fee_inputs:)
      @invoice = invoice
      @fee_inputs = fee_inputs
      super
    end

    # Runs at finalization only, once taxes and credit notes are in: a draft shows no wallet credit, as v1.
    def call
      result.prepaid_credit_amount_cents = 0
      result.wallet_transactions = []
      return result unless invoice.organization.catalog_wallets_enabled?
      return result if fee_inputs.empty? || !invoice.total_amount_cents.positive?

      ActiveRecord::Base.transaction do
        # Entries are picked by what they have left, so the pick and the debits share the ledger's lock.
        Customers::LockService.call(customer_id: invoice.customer_id, scope: :catalog_wallet) do
          spending = SpendingRules::ComputeService.call!(
            fee_inputs:, tax_application: CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_consumption]
          )
          result.wallet_transactions = spending.wallet_spends.map { debit(it) }
          record_coverage
        end
      end

      result
    end

    private

    attr_reader :invoice, :fee_inputs

    def debit(wallet_spend)
      Ledger::DebitService.call!(
        wallet: wallet_spend.wallet,
        reason: :invoice_application,
        consumptions: wallet_spend.consumptions,
        invoice:
      ).wallet_transaction
    end

    # Read from the committed rows: a retried finalization replays the first debit, whose rows can differ from a new pick.
    def record_coverage
      coverage = CatalogWalletConsumption
        .where(outbound_transaction: result.wallet_transactions)
        .group(:fee_id)
        .sum(:credit_amount_cents)

      fee_inputs.each do |input|
        input.fee.update!(precise_wallet_coverage_after_tax_amount_cents: coverage.fetch(input.fee.id, 0))
      end

      result.prepaid_credit_amount_cents = coverage.values.sum
      invoice.prepaid_credit_after_tax_amount_cents = result.prepaid_credit_amount_cents
      invoice.total_amount_cents -= result.prepaid_credit_amount_cents
    end
  end
end
