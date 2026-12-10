# frozen_string_literal: true

module WalletStamps
  class StopJob < ApplicationJob
    queue_as :low_priority

    retry_on BaseService::LockAcquisitionFailure,
      BaseLockService::FailedToAcquireLock,
      attempts: MAX_LOCK_RETRY_ATTEMPTS,
      wait: random_lock_retry_delay

    def perform(customer, effective_from = nil)
      WalletStamps::StopService.call!(customer:, effective_from:)
    end
  end
end
