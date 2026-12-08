# frozen_string_literal: true

module PaymentProviders
  module Stripe
    class RegisterWebhookService < BaseService
      Result = BaseResult[:payment_provider]

      def initialize(payment_provider, version: ::Stripe.api_version)
        @version = version
        super(payment_provider)
      end

      def call
        # A job retried after the connection was deleted registers nothing, but finishes deleting a sandbox's live endpoint.
        if payment_provider.discarded?
          PaymentProviders::Stripe::DisconnectLiveModeService.call!(payment_provider) if organization.sandbox?
          return result
        end

        params = webhook_endpoint_shared_params
        params[:api_version] = version
        registered_with = api_key

        stripe_webhook = ::Stripe::WebhookEndpoint.create(
          params,
          {api_key: registered_with}
        )

        # The row is locked and reloaded so a settings change saved during the Stripe call is kept, and a key saved
        # meanwhile wins: its own job registers on its account, and this endpoint must not overwrite it.
        key_kept = payment_provider.with_lock do
          next false if payment_provider.secret_key != registered_with

          payment_provider.update!(webhook_id: stripe_webhook.id, webhook_secret: stripe_webhook.secret)
        end
        unless key_kept
          delete_orphan_endpoint(stripe_webhook.id, registered_with)
          return result
        end

        # The first call with the key: Stripe tells whether it is live, whatever the key looks like.
        PaymentProviders::Stripe::DisconnectLiveModeService.call!(payment_provider) if stripe_webhook[:livemode] && organization.sandbox?

        result.payment_provider = payment_provider
        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue ::Stripe::AuthenticationError, ::Stripe::PermissionError => e
        deliver_error_webhook(action: "payment_provider.register_webhook", message: e.message, code: e.code)
        result
      rescue ::Stripe::InvalidRequestError => e
        raise if e.message != "You have reached the maximum of 16 test webhook endpoints."

        deliver_error_webhook(action: "payment_provider.register_webhook", message: e.message, code: e.code)
        result
      end

      private

      attr_reader :version

      # Nothing refers to an endpoint made with a key replaced meanwhile, and its events would fail the signature
      # check, so it is deleted with the key that made it. An endpoint already gone or a key Stripe refuses has nothing
      # left to delete; other errors raise.
      def delete_orphan_endpoint(webhook_id, key)
        ::Stripe::WebhookEndpoint.delete(webhook_id, {}, {api_key: key})
      rescue ::Stripe::AuthenticationError, ::Stripe::PermissionError
        nil
      rescue ::Stripe::InvalidRequestError => e
        raise unless e.http_status == 404
      end
    end
  end
end
