# frozen_string_literal: true

module Invoices
  class CloseCreditPurchaseService < BaseService
    include Invoices::CreditPurchaseLock

    Result = BaseResult[:invoice]

    EXHAUSTED_ERROR_CODE = "tax_provider_unavailable"
    EXHAUSTED_ERROR_MESSAGE = "Taxes could not be computed for this credit purchase."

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

      wallet_transaction = invoice.purchased_catalog_wallet_transaction
      return result.not_found_failure!(resource: "wallet_transaction") unless wallet_transaction

      ActiveRecord::Base.transaction do
        with_credit_purchase_lock(invoice, wallet_transaction) do
          next unless invoice.credit_purchase_awaiting_taxes?

          Invoices::ProviderTaxes::RecordTaxErrorService.call!(invoice:, code: error_code, message: error_message)
          record_customer_tax_error if record_customer_tax_error?
          # A purchase finalized before its payment stays visible, for the customer to retry its taxes.
          invoice.update!(status: wallet_transaction.finalizes_before_payment? ? :failed : :closed, tax_status: :failed)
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
          integration: invoice.tax_integration_customer&.integration,
          code: error_code,
          message: error_message
        )
      )
    end
  end
end
