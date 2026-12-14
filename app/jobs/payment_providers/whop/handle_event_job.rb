# frozen_string_literal: true

module PaymentProviders
  module Whop
    class HandleEventJob < ApplicationJob
      queue_as do
        if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_PAYMENTS"])
          :payments
        else
          :providers
        end
      end

      # Whop got its 200 and will not send the event again, so this retries for about three days, as Whop does: long
      # enough to fix a key Whop refuses.
      retry_on LagoHttpClient::HttpError, Invoices::Payments::ConnectionError, Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 17
      # A refund event can arrive before its create recorded the refund.
      retry_on BaseService::NotFoundFailure, wait: :polynomially_longer, attempts: 6
      retry_on BaseService::LockAcquisitionFailure, ActiveRecord::Deadlocked, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

      def perform(payment_provider:, event:)
        PaymentProviders::Whop::HandleEventService.call!(payment_provider:, event_json: event)
      end
    end
  end
end
