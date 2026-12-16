# frozen_string_literal: true

module Invoices
  module Payments
    class RetryService < BaseService
      Result = BaseResult[:invoice, :payment_method]

      # v1 keeps accepting any payment method override and ignoring what it cannot use; v2
      # refuses an override that would not charge the method it names.
      # With multi_connection, connection_code names another payment connection of the customer: the
      # invoice is collected through it from this retry on.
      def initialize(invoice:, payment_method_params: {}, validate_payment_method: false, connection_code: nil)
        @invoice = invoice
        @payment_method_params = payment_method_params
        @validate_payment_method = validate_payment_method
        @connection_code = connection_code

        super
      end

      def call
        return result.not_found_failure!(resource: "invoice") if invoice.blank?
        return result.forbidden_failure!(code: "organization_deactivated") if invoice.organization.billing_paused?
        if connection_code.present?
          return result.forbidden_failure! unless invoice.organization.feature_flag_enabled?(:multi_connection)
          return result.single_validation_failure!(field: :connection_code, error_code: "connection_not_found") unless connection
        end
        return result.single_validation_failure!(field: :payment_method, error_code: "invalid_payment_method") if shared_payment_token_chosen?
        return result if validate_payment_method && !valid_payment_method?
        if validate_payment_method && !invoice_connection_payment_method?
          return result.single_validation_failure!(field: :payment_method, error_code: "invalid_payment_method")
        end

        if invoice.draft? || invoice.voided? || invoice.payment_succeeded? || failed_credit_purchase?
          return result.not_allowed_failure!(code: "invalid_status")
        end

        unless invoice.ready_for_payment_processing?
          return result.not_allowed_failure!(code: "payment_processor_is_currently_handling_payment")
        end

        switch_payment_connection if connection

        create_result = Invoices::Payments::CreateService.call_async(invoice:, payment_method_params:)
        deliver_webhook if create_result.payment_provider.nil? && !invoice.payment_provider_customer&.manual?

        result.invoice = invoice

        result
      end

      private

      attr_reader :invoice, :payment_method_params, :validate_payment_method, :connection_code

      delegate :customer, to: :invoice

      # Its total is 0 until its taxes are computed again, which a payment would settle as paid.
      def failed_credit_purchase?
        invoice.credit_purchase? && invoice.failed?
      end

      def shared_payment_token_chosen?
        payment_method_id = payment_method_params&.dig(:payment_method_id)
        payment_method_id.present? && customer.payment_methods.find_by(id: payment_method_id)&.shared_payment_token?
      end

      def valid_payment_method?
        if payment_method_params.present? && payment_method_params[:payment_method_id].present?
          result.payment_method = customer.payment_methods.find_by(id: payment_method_params[:payment_method_id])
        end

        PaymentMethods::ValidateService.new(result, payment_method: payment_method_params).valid?
      end

      # With multi_connection, the invoice is collected through its payment connection, which cannot charge
      # a method of another connection of the customer.
      def invoice_connection_payment_method?
        return true unless result.payment_method
        return true unless invoice.organization.feature_flag_enabled?(:multi_connection)

        result.payment_method.payment_provider_customer_id == (connection || invoice.payment_provider_customer)&.id
      end

      def connection
        return if connection_code.blank?

        @connection ||= customer.payment_connection(connection_code)
      end

      # The lock serializes concurrent retries on the unique (invoice_id, category) snapshot.
      def switch_payment_connection
        invoice.with_lock do
          snapshot = invoice.payment_connection || invoice.build_payment_connection(organization_id: invoice.organization_id)
          snapshot.update!(payment_provider_customer: connection)
        end
      end

      def deliver_webhook
        SendWebhookJob.perform_later(
          "invoice.payment_failure", invoice, error_details: {code: "customer_must_have_payment_provider"}
        )
      end
    end
  end
end
