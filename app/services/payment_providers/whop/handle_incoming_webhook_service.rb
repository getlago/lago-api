# frozen_string_literal: true

module PaymentProviders
  module Whop
    class HandleIncomingWebhookService < BaseService
      Result = BaseResult[:event]

      TOLERANCE = 5.minutes

      def initialize(organization_id:, body:, webhook_id:, timestamp:, signature:, code: nil)
        @organization_id = organization_id
        @body = body
        @webhook_id = webhook_id
        @timestamp = timestamp
        @signature = signature
        @code = code

        super
      end

      def call
        payment_provider_result = PaymentProviders::FindService.call(
          organization_id:,
          code:,
          payment_provider_type: "whop"
        )
        return payment_provider_result unless payment_provider_result.success?

        payment_provider = payment_provider_result.payment_provider
        return webhook_failure("Webhook secret is missing") if payment_provider.webhook_secret.blank?
        return webhook_failure("Webhook timestamp is outside the tolerance") unless timestamp_within_tolerance?
        return webhook_failure("Invalid webhook signature") unless valid_signature?(payment_provider.webhook_secret)

        PaymentProviders::Whop::HandleEventJob.perform_later(payment_provider:, event: body)

        result.event = body
        result
      end

      private

      attr_reader :organization_id, :body, :webhook_id, :timestamp, :signature, :code

      def webhook_failure(message)
        result.service_failure!(code: "webhook_error", message:)
      end

      def timestamp_within_tolerance?
        return false unless timestamp.to_s.match?(/\A\d+\z/)

        (Time.current.to_i - timestamp.to_i).abs <= TOLERANCE.to_i
      end

      # Standard Webhooks: the header lists space-separated `v1,<base64>` signatures of `id.timestamp.body`, keyed with
      # the secret exactly as Whop returned it.
      def valid_signature?(secret)
        return false if webhook_id.blank? || signature.blank?

        expected = Base64.strict_encode64(OpenSSL::HMAC.digest("SHA256", secret, "#{webhook_id}.#{timestamp}.#{body}"))

        signature.split(" ").any? do |versioned|
          version, value = versioned.split(",", 2)
          version == "v1" && value.present? && ActiveSupport::SecurityUtils.secure_compare(expected, value)
        end
      end
    end
  end
end
