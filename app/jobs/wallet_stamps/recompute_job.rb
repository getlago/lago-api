# frozen_string_literal: true

module WalletStamps
  class RecomputeJob < ApplicationJob
    queue_as :low_priority

    retry_on BaseService::LockAcquisitionFailure,
      BaseLockService::FailedToAcquireLock,
      attempts: MAX_LOCK_RETRY_ATTEMPTS,
      wait: random_lock_retry_delay

    def perform(customer, after_flag_on = false)
      WalletStamps::RecomputeService.call!(customer:, after_flag_on:)
    end
  end
end
