# frozen_string_literal: true

module Invoices
  class RetryCreditPurchaseService < BaseService
    include Invoices::CreditPurchaseLock

    Result = BaseResult[:invoice]

    def initialize(invoice:)
      @invoice = invoice
      super
    end

    def call
      wallet_transaction = invoice.purchased_catalog_wallet_transaction
      return result.not_found_failure!(resource: "wallet_transaction") unless wallet_transaction

      wallet = wallet_transaction.catalog_wallet

      # Same lock order as CatalogWallets::ThresholdTopUp::CreateService: contract, customer, wallet.
      wallet.contract.with_lock("FOR NO KEY UPDATE", requires_new: true) do
        with_credit_purchase_lock(invoice, wallet_transaction) do
          next result.not_allowed_failure!(code: "invalid_status") unless invoice.failed? && wallet_transaction.failed?
          next result.forbidden_failure!(code: "contract_not_active") unless wallet.contract.open_for_wallet_credit?
          next result.not_found_failure!(resource: "contract_wallet") if wallet.discarded?
          next result.forbidden_failure!(code: "automatic_top_up_pending") if automatic_top_up_pending?(wallet_transaction)

          wallet_transaction.update!(status: :pending, failed_at: nil)
          invoice.update!(status: :open, tax_status: :pending)
          Invoices::ProviderTaxes::PullTaxesAndApplyJob.perform_after_commit(invoice:)
          result.invoice = invoice
        end
      end

      result
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :invoice

    # The wallet keeps one pending automatic top-up at a time (index_catalog_wallet_transactions_one_pending_ongoing_balance).
    def automatic_top_up_pending?(wallet_transaction)
      wallet_transaction.allocation_type_ongoing_balance? &&
        wallet_transaction.catalog_wallet.transactions.pending.allocation_type_ongoing_balance.exists?
    end
  end
end
