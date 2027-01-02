# frozen_string_literal: true

module PaymentProviders
  module CheckoutCom
    class HandleEventService < BaseService
      # Webhook event type => the payment status it reports. Delivery is
      # at-least-once and unordered, so handlers must be idempotent and must
      # not downgrade a settled payment.
      EVENT_STATUSES = {
        "payment_approved" => "Authorized",
        "payment_captured" => "Captured",
        "payment_declined" => "Declined",
        "payment_capture_declined" => "Declined",
        "payment_voided" => "Voided",
        "payment_expired" => "Expired",
        "payment_canceled" => "Canceled"
      }.freeze

      PAYMENT_SERVICE_CLASS_MAP = {
        "Invoice" => Invoices::Payments::CheckoutComService,
        "PaymentRequest" => PaymentRequests::Payments::CheckoutComService
      }.freeze

      def initialize(organization:, event_json:)
        @organization = organization
        @event_json = event_json

        super
      end

      def call
        status = EVENT_STATUSES[event["type"]]
        return result unless status
        return result if provider_payment_id.blank?

        payment_service_class.call!(
          :update_payment_status,
          organization_id: organization.id,
          status:,
          amount_cents: amount_cents,
          checkout_com_payment: ::PaymentProviders::CheckoutComProvider::CheckoutComPayment.new(
            id: provider_payment_id,
            status:,
            metadata: metadata,
            source_id: data.dig("source", "id"),
            provider_customer_id: data.dig("customer", "id"),
            card_details: card_details
          )
        )

        result
      end

      private

      attr_reader :organization, :event_json

      def event
        @event ||= JSON.parse(event_json)
      end

      def data
        @data ||= event["data"] || {}
      end

      def metadata
        @metadata ||= (data["metadata"] || {}).symbolize_keys
      end

      def provider_payment_id
        data["id"]
      end

      def payment_service_class
        PAYMENT_SERVICE_CLASS_MAP.fetch(metadata[:lago_payable_type] || "Invoice") do
          raise NameError, "Invalid lago_payable_type: #{metadata[:lago_payable_type]}"
        end
      end

      def amount_cents
        return if data["amount"].nil? || data["currency"].nil?

        ::PaymentProviders::CheckoutComProvider.from_checkout_com_amount(data["amount"], data["currency"])
      end

      def card_details
        source = data["source"] || {}
        return {} unless source["type"] == "card" || source["last4"].present?

        PaymentMethods::CardDetails.new(
          type: source["type"],
          last4: source["last4"],
          brand: source["scheme"],
          expiration_month: source["expiry_month"],
          expiration_year: source["expiry_year"],
          card_holder_name: source["name"],
          issuer: source["issuer"]
        ).to_h
      end
    end
  end
end
