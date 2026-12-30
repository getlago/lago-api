# frozen_string_literal: true

module PaymentProviders
  module Whop
    class RegisterWebhookJob < ApplicationJob
      queue_as "providers"

      retry_on LagoHttpClient::HttpError, Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 6

      def perform(whop_provider, registration_id)
        PaymentProviders::Whop::RegisterWebhookService.call!(whop_provider, registration_id:)
      end
    end
  end
end
