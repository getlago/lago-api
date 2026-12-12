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

      retry_on LagoHttpClient::HttpError, Invoices::Payments::ConnectionError, Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 6
      retry_on BaseService::LockAcquisitionFailure, ActiveRecord::Deadlocked, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

      def perform(payment_provider:, event:)
        PaymentProviders::Whop::HandleEventService.call!(payment_provider:, event_json: event)
      end
    end
  end
end
