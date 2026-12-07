# frozen_string_literal: true

module PaymentProviders
  module Stripe
    class RotateKeyWebhookJob < ApplicationJob
      queue_as "providers"

      # The provider is live: a lost run would leave it on an endpoint the new key may not reach.
      retry_on(*PaymentProviders::StripeProvider::TRANSIENT_ERRORS, wait: :polynomially_longer, attempts: 6, jitter: 0.75)

      # Two quick key changes must not register two endpoints, one of them orphaned.
      unique :until_executed, on_conflict: :log

      def perform(stripe_provider)
        PaymentProviders::Stripe::RotateKeyWebhookService.call!(stripe_provider)
      end
    end
  end
end
