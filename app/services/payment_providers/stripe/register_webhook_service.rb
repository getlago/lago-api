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

        stripe_webhook = ::Stripe::WebhookEndpoint.create(
          params,
          {api_key:}
        )

        payment_provider.update!(
          webhook_id: stripe_webhook.id,
          webhook_secret: stripe_webhook.secret
        )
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
    end
  end
end
