# frozen_string_literal: true

module Invoices
  class CloseCreditPurchaseService < BaseService
    Result = BaseResult[:invoice]

    EXHAUSTED_ERROR_CODE = "tax_provider_unavailable"
    EXHAUSTED_ERROR_MESSAGE = "The tax provider could not be reached after several attempts."

    def initialize(invoice:, error_code:, error_message: nil, notify_customer: false)
      @invoice = invoice
      @error_code = error_code
      @error_message = error_message
      @notify_customer = notify_customer
      super
    end

    def call
      result.invoice = invoice
      return result unless invoice.is_a?(Invoice) && invoice.credit_purchase?

      wallet_transaction = CatalogWalletTransaction.find_by(invoice_id: invoice.id)
      return result.not_found_failure!(resource: "wallet_transaction") unless wallet_transaction

      ActiveRecord::Base.transaction do
        # Contract wallet lock order, AGENTS.md: the wallet, the entry, then the invoice row.
        Customers::LockService.call(customer_id: invoice.customer_id, scope: :catalog_wallet) do
          wallet_transaction.catalog_wallet.lock!("FOR NO KEY UPDATE")
          wallet_transaction.lock!("FOR NO KEY UPDATE")
          # A failed tax attempt can leave unsaved changes on the invoice, which lock! refuses.
          invoice.reload(lock: true)
          next unless invoice.credit_purchase_awaiting_taxes?

          Invoices::ProviderTaxes::RecordTaxErrorService.call!(invoice:, code: error_code, message: error_message)
          record_customer_tax_error if record_customer_tax_error?
          invoice.update!(status: :closed, tax_status: :failed)
          CatalogWallets::Ledger::FailService.call!(wallet_transaction:)
          deliver_tax_error_webhook if notify_customer
        end
      end

      result
    end

    private

    attr_reader :invoice, :error_code, :error_message, :notify_customer

    # As the wallet refresh does: automatic top-ups and the refresh skip the customer until an address change
    # deletes this error. The customer's wallet lock keeps two purchases from recording it twice.
    def record_customer_tax_error?
      address_refused = [error_code, error_message].any? do
        it.to_s.include?(Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID)
      end

      address_refused && !invoice.customer.error_details.tax_error.exists?
    end

    def record_customer_tax_error
      ErrorDetails::CreateService.call!(
        owner: invoice.customer,
        organization: invoice.organization,
        params: {
          error_code: :tax_error,
          details: {tax_error: error_code, tax_error_message: error_message}.compact
        }
      )
    end

    def deliver_tax_error_webhook
      SendWebhookJob.perform_after_commit(
        "customer.tax_provider_error",
        invoice.customer,
        **Integrations::Aggregator::BaseService.tax_error_webhook_options(
          integration: invoice.customer.tax_customer&.integration,
          code: error_code,
          message: error_message
        )
      )
    end
  end
end
