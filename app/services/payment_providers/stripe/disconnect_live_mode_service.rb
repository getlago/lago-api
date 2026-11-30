# frozen_string_literal: true

module PaymentProviders
  module Stripe
    # A sandbox only connects Stripe in test mode. When Stripe itself reports a sandbox connection live, whatever its key
    # looks like, the connection is deleted so the sandbox never charges a real card, and the organization is told.
    class DisconnectLiveModeService < BaseService
      Result = BaseResult[:payment_provider]

      ERROR_CODE = "sandbox_live_mode"
      ERROR_MESSAGE = "This connection is in live mode, so it was turned off in the sandbox."

      def call
        return result.forbidden_failure!(code: "organization_not_sandbox") unless organization.sandbox?

        result.payment_provider = payment_provider
        return result unless disconnect

        deliver_error_webhook(action: "payment_provider.disconnect_live_mode", message: ERROR_MESSAGE, code: ERROR_CODE)
        unregister_webhook
        result
      end

      private

      # Whether this call disconnected it: parallel live events lock the row, and the later ones find it discarded.
      def disconnect
        ApplicationRecord.transaction do
          payment_provider.lock!
          next false if payment_provider.discarded?

          # While the customers still point at the connection: afterwards the checkout links cannot be expired.
          PaymentProviders::Stripe::ExpirePaymentIntentsService.call!(payment_provider)
          # An agent storefront that uses it keeps its code, and fails until Stripe is connected again in test mode.
          PaymentProviders::DestroyService.call!(payment_provider, force: true)
          true
        end
      end

      # Stops Stripe from sending live events to the sandbox. An endpoint already gone or a key Stripe refuses has
      # nothing left to delete; other errors raise, so the job fails with the endpoint still to delete.
      def unregister_webhook
        return if payment_provider.webhook_id.blank?

        begin
          ::Stripe::WebhookEndpoint.delete(payment_provider.webhook_id, {}, {api_key:})
        rescue ::Stripe::AuthenticationError, ::Stripe::PermissionError
          return
        rescue ::Stripe::InvalidRequestError => e
          raise unless e.http_status == 404
        end

        payment_provider.update!(webhook_id: nil)
      end
    end
  end
end
