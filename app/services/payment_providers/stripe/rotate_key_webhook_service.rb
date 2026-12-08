# frozen_string_literal: true

module PaymentProviders
  module Stripe
    # NOTE: Runs after the secret key of an existing provider changed. A key of the same Stripe account still
    #       sees the stored endpoint, whose signing secret does not depend on the key, so it is kept and only its
    #       URL is refreshed (the code may have changed in the same save). A key of another account or mode
    #       cannot see it, so a new endpoint is registered. Registering in both cases would leave the stored
    #       endpoint sending events signed with a secret Lago no longer holds.
    class RotateKeyWebhookService < BaseService
      Result = BaseResult

      def call
        return result if payment_provider.discarded?

        endpoint = stored_endpoint
        return result if endpoint == :unreadable

        if endpoint
          PaymentProviders::Stripe::RefreshWebhookService.call!(payment_provider)
          PaymentProviders::Stripe::DisconnectLiveModeService.call!(payment_provider) if endpoint[:livemode] && organization.sandbox?
        else
          PaymentProviders::Stripe::RegisterWebhookService.call!(payment_provider)
        end

        result
      end

      private

      # Returns nil when the new key cannot see the stored endpoint. An invalid key also lands here: the register
      # service then reports it with an error webhook.
      def stored_endpoint
        return if payment_provider.webhook_id.blank?

        ::Stripe::WebhookEndpoint.retrieve(payment_provider.webhook_id, {api_key:})
      rescue ::Stripe::AuthenticationError
        nil
      # A restricted key of the same account may lack read access: registering would leave the stored endpoint sending
      # events signed with a secret Lago no longer holds, so it is kept and the error reported. Only this lookup is
      # covered, so a failure while disconnecting a sandbox from live mode still fails the job.
      rescue ::Stripe::PermissionError => e
        deliver_error_webhook(action: "payment_provider.register_webhook", message: e.message, code: e.code)
        :unreadable
      rescue ::Stripe::InvalidRequestError => e
        raise if e.code != "resource_missing"

        nil
      end
    end
  end
end
