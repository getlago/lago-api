# frozen_string_literal: true

module CreditNotes
  module Refunds
    class WhopCreateJob < ApplicationJob
      queue_as "providers"

      # Safe to retry: the credit note is the idempotency key, so Whop answers a replayed request with the refund it
      # already made.
      retry_on LagoHttpClient::HttpError, Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 6

      def perform(credit_note)
        CreditNotes::Refunds::WhopService.new(credit_note).create.raise_if_error!
      end
    end
  end
end
