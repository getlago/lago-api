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
          return result unless self.class.lago_payment?(metadata, payment_provider)

          return result if whop_payment_id.blank? || whop_payment["id"] != whop_payment_id

          payment = find_payment(metadata)
          return result if payment&.provider_payment_id.present? && payment.provider_payment_id != whop_payment_id

          status = PaymentProviders::WhopProvider.payment_status(whop_payment, event_type: event_type || pending_event_type(whop_payment))

          currency = whop_payment.dig("presentment_total", "currency").to_s.upcase
          if payment.nil? && metadata["lago_payment_id"].blank? && event_type == "payment.failed" && payment_provider.refused_status?(status)
            fail_checkout_purchases(metadata, currency)
            return result
          end

          result.payment = PAYMENT_SERVICE_CLASS_MAP.fetch(metadata["lago_payable_type"]).call!(
            :update_payment_status,
            payment_provider:,
            payment:,
            whop_payment_id: whop_payment["id"],
            status:,
            voidable: whop_payment["voidable"] == true,
            amount_cents: collected_amount_cents(whop_payment),
            currency:,
            metadata:
          ).payment

          result
        end

        # Several Lago connections, in one organization or more, can share a Whop account: each handles only what it
        # started.
        def self.lago_payment?(metadata, payment_provider)
          metadata.is_a?(Hash) &&
            metadata["lago_payment_provider_id"] == payment_provider.id &&
            PAYMENT_SERVICE_CLASS_MAP.key?(metadata["lago_payable_type"])
        end

        private

        attr_reader :payment_provider, :whop_payment_id, :event_type

        def client
          @client ||= PaymentProviders::Whop::Client.new(payment_provider)
        end

        # A charge Lago started carries its Lago payment id, known before Whop answers with its own id. Once bound to a
        # Whop payment, a Lago payment takes no report about another one.
        def find_payment(metadata)
          payments = Payment.where(payment_provider_id: payment_provider.id, organization_id: payment_provider.organization_id)
          (metadata["lago_payment_id"].presence && payments.find_by(id: metadata["lago_payment_id"])) ||
            payments.find_by(provider_payment_id: whop_payment_id)
        end

        # Hosted checkout has no local payment until collection. Only pending credit purchases need resolution.
        def fail_checkout_purchases(metadata, currency)
          organization_id = payment_provider.organization_id
          payable_id = metadata["lago_payable_id"]
          return if payable_id.blank? || currency.blank?

          purchases = Invoice.where(organization_id:, currency:, status: %i[open finalized]).credit_purchase
          if metadata["lago_payable_type"] == "PaymentRequest"
            request = PaymentRequest.find_by(organization_id:, id: payable_id)
            return if !request || request.payment_succeeded?

            purchases = purchases.where(id: request.invoices.select(:id))
          else
            purchases = purchases.where(id: payable_id)
          end

          purchases.preload(:purchased_catalog_wallet_transaction).find_each do |invoice|
            next unless invoice.purchased_catalog_wallet_transaction&.pending?

            Invoices::UpdateService.call!(
              invoice:, params: {payment_status: "failed", ready_for_payment_processing: true},
              provider_update: true, payment_refused: true, webhook_notification: true
            )
          end
        end

        # Without a webhook, an off-session charge waiting for 3D Secure only shows in the payment's status.
        def pending_event_type(whop_payment)
          return unless PaymentProviders::WhopProvider::PROCESSING_STATUSES.include?(whop_payment["status"])

          "payment.requires_action" if client.retrieve_payment_status(whop_payment["id"])["status"] == "requires_action"
        end

        # What Whop collected towards what Lago asked for, in the currency the buyer paid: `total` is converted to the
        # account's settlement currency, and tax Whop adds on top of the price is not part of what Lago asked for.
        def collected_amount_cents(whop_payment)
          total = PaymentProviders::Whop::Client.amount_cents(whop_payment["presentment_total"])
          return total unless total && whop_payment["tax_behavior"] == "exclusive"

          total - (PaymentProviders::Whop::Client.amount_cents(whop_payment["presentment_tax_amount"]) || 0)
        end
      end
    end
  end
end
