# frozen_string_literal: true

module PaymentProviders
  module CheckoutCom
    class HandleIncomingWebhookService < BaseService
      Result = BaseResult[:event]

      def initialize(organization_id:, body:, signature:, code: nil)
        @organization_id = organization_id
        @body = body
        @signature = signature
        @code = code

        super
      end

      def call
        payment_provider_result = PaymentProviders::FindService.call(
          organization_id:,
          code:,
          payment_provider_type: "checkout_com"
        )

        return payment_provider_result unless payment_provider_result.success?

        webhook_secret = payment_provider_result.payment_provider.webhook_secret
        if webhook_secret.blank?
          return result.service_failure!(code: "webhook_error", message: "Webhook secret is missing")
        end

        # Checkout.com signs the raw body with HMAC-SHA256 and sends the hex
        # digest in the Cko-Signature header.
        expected_signature = OpenSSL::HMAC.hexdigest("sha256", webhook_secret, body.to_s)

        unless ActiveSupport::SecurityUtils.secure_compare(expected_signature, signature.to_s.downcase)
          return result.service_failure!(code: "webhook_error", message: "Invalid signature")
        end

        PaymentProviders::CheckoutCom::HandleEventJob.perform_later(
          organization: payment_provider_result.payment_provider.organization,
          event: body
        )

        result.event = body
        result
      end

      private

      attr_reader :organization_id, :body, :signature, :code
    end
  end
end
