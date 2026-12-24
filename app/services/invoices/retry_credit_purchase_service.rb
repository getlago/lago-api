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
          next result.forbidden_failure!(code: "wallet_terminated") if wallet.terminated_at?
          next result.forbidden_failure!(code: "tax_provider_not_linked") unless invoice.customer.tax_customer
          next result.forbidden_failure!(code: "automatic_top_up_pending") if automatic_top_up_pending?(wallet_transaction)

          CatalogWallets::Ledger::ReopenService.call!(wallet_transaction:)
          reopen_invoice
          release_failed_tax_job_lock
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

    # Dated as on its finalization, so the provider taxes the retry day rather than the failed purchase's.
    def reopen_invoice
      invoice.issuing_date = invoice.issuing_date_on_finalization
      invoice.payment_due_date = invoice.snapshotted_payment_term.due_date_for(invoice.issuing_date)
      invoice.update!(status: :open, tax_status: :pending)
    end

    # The failed tax job commits the failure before it releases its uniqueness lock, which would drop the retry's job.
    def release_failed_tax_job_lock
      job = Invoices::ProviderTaxes::PullTaxesAndApplyJob.new(invoice:)
      job.lock_strategy.unlock(resource: job.lock_key)
    end

    # The wallet keeps one pending automatic top-up at a time (index_catalog_wallet_transactions_one_pending_ongoing_balance).
    def automatic_top_up_pending?(wallet_transaction)
      wallet_transaction.allocation_type_ongoing_balance? &&
        wallet_transaction.catalog_wallet.transactions.pending.allocation_type_ongoing_balance.exists?
    end
  end
end
