# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Payments
      # Voids a Whop payment Lago no longer wants collected, such as one on an invoice settled another way. A payment
      # Whop no longer lets go of is left to its webhook.
      class CancelService < BaseService
        Result = BaseResult[:payment]

        def initialize(payment:)
          @payment = payment
          super
        end

        def call
          result.payment = payment

          whop_payment = client.retrieve_payment(payment.provider_payment_id)
          return result unless whop_payment["voidable"]

          whop_payment = client.void_payment(payment.provider_payment_id)
          status = PaymentProviders::WhopProvider.payment_status(whop_payment)
          ApplyStatusService.call!(
            payment:,
            whop_payment_id: whop_payment["id"],
            status:,
            payable_payment_status: payment.payment_provider.determine_payment_status(status)
          )

          result
        rescue LagoHttpClient::HttpError => e
          raise Invoices::Payments::ConnectionError, e if e.error_code.to_i >= 500 || e.error_code.to_i == 429

          Rails.logger.info("Whop payment not voidable for payment #{payment.id}: #{e.error_code}")
          result
        end

        private

        attr_reader :payment

        def client
          @client ||= PaymentProviders::Whop::Client.new(payment.payment_provider)
        end
      end
    end
  end
end
