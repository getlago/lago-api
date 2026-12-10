# frozen_string_literal: true

module WalletStamps
  class RecomputeJob < ApplicationJob
    queue_as :low_priority

    retry_on BaseService::LockAcquisitionFailure,
      BaseLockService::FailedToAcquireLock,
      attempts: MAX_LOCK_RETRY_ATTEMPTS,
      wait: random_lock_retry_delay

    def perform(customer, after_flag_on = false, flipped_at = nil)
      WalletStamps::RecomputeService.call!(customer:, after_flag_on:, flipped_at:)
    end
  end
end
