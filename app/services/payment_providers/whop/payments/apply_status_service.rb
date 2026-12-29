# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Payments
      # The charge response, the webhooks and the refresh can each report a payment, in any order. A succeeded payment
      # stays succeeded, a failed one only moves to succeeded, and a report that changes nothing is skipped, so the side
      # effects of a status run once.
      class ApplyStatusService < BaseService
        Result = BaseResult[:payment, :updated]

        def initialize(payment:, whop_payment_id:, status:, payable_payment_status:, voidable: false)
          @payment = payment
          @whop_payment_id = whop_payment_id
          @status = status
          @payable_payment_status = payable_payment_status.to_s
          @voidable = voidable

          super
        end

        def call
          result.payment = payment
          void_uncollected if voidable && payable_payment_status == "failed" && !payment.succeeded?
          result.updated = payment.new_record? ? apply : payment.with_lock { applicable? && apply }
          result
        end

        private

        attr_reader :payment, :whop_payment_id, :status, :payable_payment_status, :voidable

        def applicable?
          return false if payment.payable_payment_status == "succeeded"
          return false if payment.payable_payment_status == "failed" && payable_payment_status != "succeeded"

          !(payment.status == status && payment.payable_payment_status == payable_payment_status && payment.provider_payment_id.present?)
        end

        def apply
          payment.provider_payment_id ||= whop_payment_id
          payment.status = status
          payment.payable_payment_status = payable_payment_status
          payment.save!
          true
        end

        # Whop keeps a declined charge open and could still collect it after dunning has started another one. Lago owns
        # the retries, so a payment it records as failed is voided first. A refusal leaves it as it is: the failure
        # still stands, and a later collection is recorded.
        def void_uncollected
          PaymentProviders::Whop::Client.new(payment.payment_provider).void_payment(whop_payment_id)
        rescue LagoHttpClient::HttpError => e
          raise Invoices::Payments::ConnectionError, e if e.error_code.to_i >= 500 || e.error_code.to_i == 429
        end
      end
    end
  end
end
