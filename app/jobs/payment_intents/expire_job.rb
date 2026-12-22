# frozen_string_literal: true

module PaymentIntents
  class ExpireJob < ApplicationJob
    queue_as "providers"

    retry_on ::Stripe::RateLimitError, ::Stripe::APIConnectionError, wait: :polynomially_longer, attempts: 5
    retry_on LagoHttpClient::HttpError, Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 5

    # NOTE: jobs enqueued by the previous version carry only the invoice.
    def perform(invoice, payment_intent = nil)
      PaymentIntents::ExpireService.call!(invoice:, payment_intent:)
    end
  end
end
