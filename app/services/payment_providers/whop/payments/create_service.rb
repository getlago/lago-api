# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Payments
      class CreateService < BaseService
        Result = BaseResult[:payment, :error_message, :error_code, :reraise, :should_retry]

        # Refusals that come from the connection, not the payment: the merchant has to fix the key.
        CONFIGURATION_ERROR_CODES = [401, 403].freeze

        def initialize(payment:, reference:, metadata:)
          @payment = payment
          @reference = reference
          @metadata = metadata

          super
        end

        def call
          result.payment = payment

          whop_payment = client.create_payment(payment_params, idempotency_key: "payment-#{payment.id}")

          # Whop collects in the background: a webhook may already have recorded the outcome.
          status = PaymentProviders::WhopProvider.payment_status(whop_payment)
          ApplyStatusService.call!(
            payment:,
            whop_payment_id: whop_payment["id"],
            status:,
            payable_payment_status: payment.payment_provider.determine_payment_status(status),
            voidable: whop_payment["voidable"] == true
          )

          result
        rescue LagoHttpClient::HttpError => e
          # The idempotency key makes a retry safe: Whop answers it with the payment it already created.
          raise Invoices::Payments::RateLimitError, e if e.error_code.to_i == 429
          raise Invoices::Payments::ConnectionError, e if e.error_code.to_i >= 500 || e.error_code.to_i == 409

          prepare_failed_result(e, reraise: CONFIGURATION_ERROR_CODES.include?(e.error_code.to_i))
        rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET, SocketError => e
          raise Invoices::Payments::ConnectionError, e
        end

        private

        attr_reader :payment, :reference, :metadata

        delegate :payment_provider, :payment_provider_customer, to: :payment

        def client
          @client ||= PaymentProviders::Whop::Client.new(payment_provider)
        end

        # The variant only carries the price, so charges of the same amount reuse one on the Whop account. The
        # invoice reference travels in the metadata. Lago's total already includes the invoice's taxes, so Whop takes
        # it as tax-inclusive rather than adding tax on top.
        def payment_params
          {
            account_id: payment_provider.account_id,
            member_id: payment_provider_customer.provider_customer_id,
            payment_method_id: payment.payment_method&.provider_method_id,
            off_session: true,
            variant: {
              currency: payment.amount_currency.downcase,
              billing_type: "one_time",
              initial_price: Money.from_cents(payment.amount_cents, payment.amount_currency).to_f,
              override_tax_type: "inclusive",
              title: "Lago payment"
            },
            metadata: metadata.merge(
              lago_reference: reference,
              lago_payment_id: payment.id,
              lago_payable_id: payment.payable_id,
              lago_payable_type: payment.payable_type,
              lago_organization_id: payment.organization_id,
              lago_payment_provider_id: payment_provider.id
            ).transform_values(&:to_s)
          }
        end

        def prepare_failed_result(error, reraise:)
          result.error_message = error.error_body
          result.error_code = error.error_code
          result.reraise = reraise

          payment.update!(status: :failed, payable_payment_status: :failed)

          result.service_failure!(code: "whop_error", message: "#{error.error_code}: #{error.error_body}")
        end
      end
    end
  end
end
