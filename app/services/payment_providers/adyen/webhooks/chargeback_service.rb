# frozen_string_literal: true

module PaymentProviders
  module Adyen
    module Webhooks
      class ChargebackService < BaseService
        def call
          status = event["additionalData"]["disputeStatus"]
          reason = event["reason"]
          # pspReference is the dispute's own id; originalReference points at the disputed payment.
          provider_payment_id = event["originalReference"]
          # NOTE: a blank originalReference would match manual payments, which store no provider id.
          return result if provider_payment_id.blank?

          payment = Payment.find_by(provider_payment_id:, organization_id: organization.id)
          return result unless payment

          if status == "Lost" && event["success"] == "true"
            return ::Payments::LoseDisputeService.call(payment:, payment_dispute_lost_at:, reason:)
          end

          result
        end

        private

        def payment_dispute_lost_at
          Time.zone.parse(event["eventDate"])
        end
      end
    end
  end
end
