# frozen_string_literal: true

module PaymentProviders
  module Whop
    # The endpoint already registered is updated in place: it keeps its secret, and the deliveries Whop is still retrying.
    class RegisterWebhookService < BaseService
      Result = BaseResult[:payment_provider]

      def initialize(payment_provider, registration_id:)
        @payment_provider = payment_provider
        @registration_id = registration_id

        super(payment_provider)
      end

      def call
        return result if payment_provider.discarded?

        create_webhook unless payment_provider.webhook_id.present? && update_webhook

        result.payment_provider = payment_provider
        result
      rescue LagoHttpClient::HttpError => e
        # A 409 means the first attempt of this registration is still running on Whop.
        raise if e.error_code.to_i >= 500 || [409, 429].include?(e.error_code.to_i)

        deliver_error_webhook(e)
        result
      end

      private

      attr_reader :payment_provider, :registration_id

      # Returns false when the endpoint was deleted on Whop.
      def update_webhook
        loop do
          updated_url = payment_provider.webhook_url
          client.update_webhook(payment_provider.webhook_id, webhook_params.merge(enabled: true))

          # The registration for a code saved meanwhile may have run before this update, which then undid it.
          break true if payment_provider.reload.webhook_url == updated_url
        end
      rescue LagoHttpClient::HttpError => e
        raise unless e.error_code.to_i == 404

        false
      end

      def create_webhook
        registered_url = payment_provider.webhook_url
        webhook = client.create_webhook(
          webhook_params.merge(resource_id: payment_provider.account_id),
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
      end

      def webhook_params
        {
          url: payment_provider.webhook_url,
          events: PaymentProviders::WhopProvider::WEBHOOK_EVENTS,
          api_version_date: PaymentProviders::WhopProvider::API_VERSION_DATE,
          title: "Lago (#{payment_provider.code})"
        }
      end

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
