# frozen_string_literal: true

module PaymentProviders
  module CheckoutCom
    module Payments
      # Merchant-initiated payment against the card stored during the first
      # hosted (customer-initiated) payment of the recurring series.
      class CreateService < BaseService
        Result = BaseResult[:payment, :error_message, :error_code, :reraise, :should_retry]

        # Checkout.com rejects a reference longer than 50 characters, and Amex
        # payments cap it at 30; reconciliation uses the metadata ids.
        REFERENCE_MAX_LENGTH = 30

        def initialize(payment:, reference:, metadata:)
          @payment = payment
          @reference = reference
          @metadata = metadata
          @invoice = payment.payable
          @provider_customer = payment.payment_provider_customer

          super
        end

        def call
          result.payment = payment

          if source_id.blank?
            return prepare_failed_result("missing_payment_method", "No stored Checkout.com payment method")
          end

          response = api_client.post(
            "/payments",
            payment_params,
            idempotency_key: "payment-#{payment.id}"
          )

          payment.provider_payment_id = response["id"]
          payment.status = response["status"]
          payment.payable_payment_status = payment.payment_provider&.determine_payment_status(payment.status)
          payment.save!

          store_payment_method(response) if %w[Captured Authorized].include?(payment.status)

          result.payment = payment
          result
        rescue LagoHttpClient::HttpError => e
          prepare_failed_result(e.error_code, e.error_body, reraise: true)
        end

        private

        attr_reader :payment, :reference, :metadata, :invoice, :provider_customer

        delegate :payment_provider, :customer, to: :provider_customer

        def api_client
          @api_client ||= ::PaymentProviders::CheckoutCom::ApiClient.new(payment_provider)
        end

        def source_id
          payment.payment_method&.provider_method_id ||
            provider_customer.payment_methods.default.first&.provider_method_id
        end

        def payment_params
          {
            source: {type: "id", id: source_id},
            amount: ::PaymentProviders::CheckoutComProvider.to_checkout_com_amount(
              payment.amount_cents, payment.amount_currency
            ),
            currency: payment.amount_currency.upcase,
            capture: true,
            payment_type: "Recurring",
            merchant_initiated: true,
            previous_payment_id: provider_customer.previous_payment_id.presence,
            processing_channel_id: payment_provider.processing_channel_id.presence,
            reference: reference.to_s.last(REFERENCE_MAX_LENGTH),
            customer: {
              id: provider_customer.provider_customer_id.presence,
              email: customer.email.presence
            }.compact.presence,
            metadata: metadata.transform_values(&:to_s)
          }
        end

        def store_payment_method(response)
          PaymentProviderCustomers::CheckoutComService.call!(
            :update_payment_method,
            checkout_com_customer: provider_customer,
            provider_method_id: response.dig("source", "id"),
            provider_payment_id: response["id"]
          )
        end

        def prepare_failed_result(error_code, error_message, reraise: false)
          result.error_message = error_message
          result.error_code = error_code
          result.reraise = reraise

          payment.update!(status: :failed, payable_payment_status: :failed)

          result.service_failure!(code: "checkout_com_error", message: "#{error_code}: #{error_message}")
        end
      end
    end
  end
end
