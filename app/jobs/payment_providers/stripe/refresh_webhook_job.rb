# frozen_string_literal: true

module PaymentProviders
  module Stripe
    class RefreshWebhookJob < ApplicationJob
      queue_as "providers"

      # A lost run would leave the endpoint on its previous URL or events, and saving the same values queues no other.
      retry_on(*PaymentProviders::StripeProvider::TRANSIENT_ERRORS, wait: :polynomially_longer, attempts: 6, jitter: 0.75)

      def perform(stripe_provider)
        PaymentProviders::Stripe::RefreshWebhookService.call!(stripe_provider)
      end
    end
  end
end
