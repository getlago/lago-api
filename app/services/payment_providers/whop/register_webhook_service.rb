# frozen_string_literal: true

module PaymentProviders
  module Whop
    class RegisterWebhookService < BaseService
      Result = BaseResult[:payment_provider]

      def initialize(payment_provider, registration_id:)
        @payment_provider = payment_provider
        @registration_id = registration_id

        super(payment_provider)
      end

      def call
        return result if payment_provider.discarded?

        registered_url = payment_provider.webhook_url
        webhook = client.create_webhook(
          {
            url: registered_url,
            events: PaymentProviders::WhopProvider::WEBHOOK_EVENTS,
            resource_id: payment_provider.account_id,
            api_version_date: PaymentProviders::WhopProvider::API_VERSION_DATE,
            title: "Lago (#{payment_provider.code})"
          },
          # A retry of this registration after a timeout gets back the endpoint its first attempt created.
          idempotency_key: "lago-webhook-#{registration_id}"
        )

        # The row is locked and reloaded: a registration for a code saved meanwhile, or a deletion, wins, and the
        # endpoint made here is the one left over.
        previous_webhook_id = payment_provider.with_lock do
          next webhook["id"] if payment_provider.discarded? || payment_provider.webhook_url != registered_url

          previous_id = payment_provider.webhook_id
          payment_provider.update!(webhook_id: webhook["id"], webhook_secret: webhook["webhook_secret"])
          previous_id
        end

        delete_webhook(previous_webhook_id) if previous_webhook_id.present? && previous_webhook_id != payment_provider.webhook_id

        result.payment_provider = payment_provider
        result
      rescue LagoHttpClient::HttpError => e
        raise if e.error_code.to_i >= 500 || e.error_code.to_i == 429

        deliver_error_webhook(e)
        result
      end

      private

      attr_reader :payment_provider, :registration_id

      def client
        @client ||= PaymentProviders::Whop::Client.new(payment_provider)
      end

      # An endpoint left over only receives events that fail the signature check, and Whop disables it: failing to
      # delete it is not worth failing the registration.
      def delete_webhook(id)
        client.delete_webhook(id)
      rescue LagoHttpClient::HttpError
        nil
      end

      def deliver_error_webhook(error)
        SendWebhookJob.perform_later(
          "payment_provider.error",
          payment_provider,
          provider_error: {
            source: "whop",
            action: "payment_provider.register_webhook",
            message: error.error_body,
            code: error.error_code
          }
        )
      end
    end
  end
end
