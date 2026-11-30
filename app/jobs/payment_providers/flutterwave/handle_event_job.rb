# frozen_string_literal: true

module PaymentProviders
  module Flutterwave
    class HandleEventJob < ApplicationJob
      queue_as do
        if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_PAYMENTS"])
          :payments
        else
          :providers
        end
      end

      # NOTE: 10 attempts back off for about 2.8 hours, to outlast a Flutterwave outage.
      retry_on(*PaymentProviders::FlutterwaveProvider::TRANSIENT_ERRORS, wait: :polynomially_longer, attempts: 10, jitter: 0.75)
      retry_on BaseService::LockAcquisitionFailure, ActiveRecord::Deadlocked, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

      def perform(organization:, event:)
        PaymentProviders::Flutterwave::HandleEventService.call!(
          organization:,
          event_json: event
        )
      end
    end
  end
end
