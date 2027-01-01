# frozen_string_literal: true

module BillingOperations
  class ProcessJob < ApplicationJob
    queue_as do
      ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_BILLING"]) ? :billing : :default
    end

    unique :until_executing, on_conflict: :log, lock_ttl: 30.minutes

    retry_on BaseLockService::FailedToAcquireLock, BaseService::LockAcquisitionFailure,
      attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay
    retry_on Sequenced::SequenceError, wait: :polynomially_longer, attempts: 15, jitter: 0.75

    def perform(customer_id, recovery_only: false)
      result = ProcessPendingService.call(customer: Customer.find(customer_id), timestamp: Time.current, recovery_only:)
      ProcessJob.perform_later(customer_id) if result.has_more_operations
      result.raise_if_error!
    end
  end
end
