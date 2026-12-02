# frozen_string_literal: true

module PaymentProviders
  module Stripe
    class HandleIncomingWebhookService < BaseService
      extend Forwardable

      Result = BaseResult[:event]

      def initialize(inbound_webhook:)
        @inbound_webhook = inbound_webhook

        super
      end

      def call
        result.event = stripe_event
        # A live event never reaches a sandbox's data: the connection is deleted instead.
        return disconnect_live_mode if stripe_event[:livemode] && organization.sandbox?

        PaymentProviders::Stripe::HandleEventJob.perform_later(
          organization:,
          event: stripe_event.to_json
        )

        result
      rescue JSON::ParserError
        result.service_failure!(code: "webhook_error", message: "Invalid payload")
      end

      private

      def_delegators :@inbound_webhook, :organization, :payload, :code, :signature

      def disconnect_live_mode
        provider_result = PaymentProviders::FindService.call(organization_id: organization.id, code:, payment_provider_type: "stripe")
        if provider_result.failure? && provider_result.error.code != "payment_provider_not_found"
          return result.fail_with_error!(provider_result.error)
        end

        provider = [provider_result.payment_provider, *deleted_providers_with_endpoint].compact.find { signed_by?(it) }
        PaymentProviders::Stripe::DisconnectLiveModeService.call!(provider) if provider
        result
      end

      # A connection deleted by an earlier live event whose endpoint delete failed: its endpoint still sends live events.
      def deleted_providers_with_endpoint
        PaymentProviders::StripeProvider.with_discarded.discarded
          .where(organization_id: organization.id, code:)
          .order(deleted_at: :desc)
          .select { it.webhook_id.present? }
      end

      # The code may now name a newer connection, whose endpoint did not send this event: it keeps its connection.
      # The event was already checked against its own endpoint when received, so its age does not matter here.
      def signed_by?(provider)
        return false if provider.webhook_secret.blank?

        ::Stripe::Webhook::Signature.verify_header(payload, signature, provider.webhook_secret, tolerance: nil)
      rescue ::Stripe::SignatureVerificationError
        false
      end

      def stripe_event
        @stripe_event ||= ::Stripe::Event.construct_from(json_payload)
      end

      def json_payload
        JSON.parse(payload, symbolize_names: true)
      end
    end
  end
end
