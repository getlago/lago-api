# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Webhooks
      # A bank debit the account holder reports as unauthorized after it settled also reaches Lago as a lost dispute.
      class DisputeEventService < BaseService
        Result = BaseResult

        # A prevented dispute settles like a lost one: the buyer has the money back.
        LOST_STATUSES = %w[lost prevented].freeze
        # Whop reports a Visa RDR case only as an alert, once the network has refunded the buyer.
        VISA_RDR = "rapid_dispute_resolution"

        def initialize(payment_provider:, event:)
          @payment_provider = payment_provider
          @event = event

          super
        end

        def call
          return result unless lost?

          whop_payment_id = data["payment_id"] || data.dig("payment", "id")
          # A blank id would match manual payments, which store no provider id.
          return result if whop_payment_id.blank?

          payment = Payment.find_by(provider_payment_id: whop_payment_id, payment_provider_id: payment_provider.id)
          return result unless payment

          payment.with_lock do
            # Whop sends the event again when the reason of a lost dispute changes.
            next if payment.invoices.where(payment_dispute_lost_at: nil).none?

            ::Payments::LoseDisputeService.call!(
              payment:,
              payment_dispute_lost_at: Time.zone.parse(event["timestamp"]),
              reason: data["reason"]
            )
          end

          result
        end

        private

        attr_reader :payment_provider, :event

        def data
          event["data"]
        end

        def lost?
          LOST_STATUSES.include?(data["status"]) || data["type"] == VISA_RDR
        end
      end
    end
  end
end
