# frozen_string_literal: true

module PaymentProviders
  module Stripe
    # A sandbox only connects Stripe in test mode. When Stripe itself reports a sandbox connection live, whatever its key
    # looks like, the connection is deleted so the sandbox never charges a real card, and the organization is told.
    class DisconnectLiveModeService < BaseService
      Result = BaseResult[:payment_provider]

      ERROR_CODE = "sandbox_live_mode"

      def call
        return result.forbidden_failure!(code: "organization_not_sandbox") unless organization.sandbox?

        unregister_webhook
        PaymentProviders::DestroyService.call!(payment_provider)

        SendWebhookJob.perform_later(
          "payment_provider.error",
          payment_provider,
          provider_error: {
            source: "stripe",
            action: "payment_provider.disconnect_live_mode",
            message: "This connection is in live mode, so it was turned off in the sandbox.",
            code: ERROR_CODE
          }
        )

        result.payment_provider = payment_provider
        result
      end

      private

      # Stops Stripe from sending live events to the sandbox. The connection is deleted even when Stripe refuses.
      def unregister_webhook
        return if payment_provider.webhook_id.blank?

        ::Stripe::WebhookEndpoint.delete(payment_provider.webhook_id, {}, {api_key:})
      rescue ::Stripe::StripeError => e
        Rails.logger.warn("Stripe webhook endpoint of a live sandbox connection not deleted: #{e.message}")
      end
    end
  end
end
