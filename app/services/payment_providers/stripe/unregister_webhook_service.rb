# frozen_string_literal: true

module PaymentProviders
  module Stripe
    # Deletes the webhook endpoint that Lago registered in the Stripe account of a connection, kept or discarded, so
    # Stripe stops sending it events. An endpoint already gone or a key Stripe refuses has nothing left to delete;
    # other errors raise, so the caller fails with the endpoint still to delete.
    class UnregisterWebhookService < BaseService
      Result = BaseResult[:payment_provider]

      def call
        result.payment_provider = payment_provider
        return result if payment_provider.webhook_id.blank?

        begin
          ::Stripe::WebhookEndpoint.delete(payment_provider.webhook_id, {}, {api_key:})
        rescue ::Stripe::AuthenticationError, ::Stripe::PermissionError
          return result
        rescue ::Stripe::InvalidRequestError => e
          raise unless e.http_status == 404
        end

        # Without validations: a discarded connection can fail them, as a live one may reuse its code.
        payment_provider.webhook_id = nil
        payment_provider.save!(validate: false)
        result
      end
    end
  end
end
