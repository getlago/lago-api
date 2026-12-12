# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Payments
      # Reads a payment from Whop and applies it to Lago. Webhooks and the refresh of payments still processing both
      # go through here, so the API, not a webhook body, decides the outcome.
      class SyncService < BaseService
        Result = BaseResult[:payment]

        PAYMENT_SERVICE_CLASS_MAP = {
          "Invoice" => Invoices::Payments::WhopService,
          "PaymentRequest" => PaymentRequests::Payments::WhopService
        }.freeze

        def initialize(payment_provider:, whop_payment_id:, event_type: nil)
          @payment_provider = payment_provider
          @whop_payment_id = whop_payment_id
          @event_type = event_type

          super
        end

        def call
          whop_payment = client.retrieve_payment(whop_payment_id)
          metadata = whop_payment["metadata"] || {}
          return result unless self.class.lago_payment?(metadata, payment_provider.organization_id)

          status = PaymentProviders::WhopProvider.payment_status(whop_payment, event_type: event_type || pending_event_type(whop_payment))
          payment = find_payment(metadata)

          result.payment = PAYMENT_SERVICE_CLASS_MAP.fetch(metadata["lago_payable_type"]).call!(
            :update_payment_status,
            payment_provider:,
            payment:,
            whop_payment_id: whop_payment["id"],
            status:,
            voidable: whop_payment["voidable"] == true,
            amount_cents: collected_amount_cents(whop_payment),
            currency: whop_payment["currency"].to_s.upcase,
            metadata:
          ).payment

          result
        end

        def self.lago_payment?(metadata, organization_id)
          metadata.is_a?(Hash) &&
            metadata["lago_organization_id"] == organization_id &&
            PAYMENT_SERVICE_CLASS_MAP.key?(metadata["lago_payable_type"])
        end

        private

        attr_reader :payment_provider, :whop_payment_id, :event_type

        def client
          @client ||= PaymentProviders::Whop::Client.new(payment_provider)
        end

        # A charge Lago started carries its Lago payment id, known before Whop answers with its own id.
        def find_payment(metadata)
          payments = Payment.where(payment_provider_id: payment_provider.id, organization_id: payment_provider.organization_id)
          (metadata["lago_payment_id"].presence && payments.find_by(id: metadata["lago_payment_id"])) ||
            payments.find_by(provider_payment_id: whop_payment_id)
        end

        # Without a webhook, an off-session charge waiting for 3D Secure only shows in the payment's status.
        def pending_event_type(whop_payment)
          return unless PaymentProviders::WhopProvider::PROCESSING_STATUSES.include?(whop_payment["status"])

          "payment.requires_action" if client.retrieve_payment_status(whop_payment["id"])["status"] == "requires_action"
        end

        # What Whop collected towards what Lago asked for: tax Whop adds on top of the price is not part of it.
        def collected_amount_cents(whop_payment)
          total = PaymentProviders::Whop::Client.amount_cents(whop_payment["total"], whop_payment["currency"])
          tax = whop_payment["tax"]
          return total unless total && tax.is_a?(Hash) && tax["behavior"] == "exclusive"

          total - (PaymentProviders::Whop::Client.amount_cents(tax["amount"], whop_payment["currency"]) || 0)
        end
      end
    end
  end
end
