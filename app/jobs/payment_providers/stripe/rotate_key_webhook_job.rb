# frozen_string_literal: true

module PaymentProviders
  module Stripe
    class RotateKeyWebhookJob < ApplicationJob
      queue_as "providers"

      # The provider is live: a lost run would leave it on an endpoint the new key may not reach.
      retry_on(*PaymentProviders::StripeProvider::TRANSIENT_ERRORS, wait: :polynomially_longer, attempts: 6, jitter: 0.75)

      # Two quick key changes must not register two endpoints, one of them orphaned. The lock is released when the
      # run starts, so a key saved during a run gets its own job, which reads the latest key. Runs that overlap are
      # settled by RegisterWebhookService, which saves an endpoint only if the key it used is still the stored one.
      unique :until_executing, on_conflict: :log

      def perform(stripe_provider)
        PaymentProviders::Stripe::RotateKeyWebhookService.call!(stripe_provider)
      end
    end
  end
end
