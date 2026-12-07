# frozen_string_literal: true

module PaymentProviders
  module Stripe
    class RotateKeyWebhookJob < ApplicationJob
      queue_as "providers"

      def perform(stripe_provider)
        PaymentProviders::Stripe::RotateKeyWebhookService.call!(stripe_provider)
      end
    end
  end
end
