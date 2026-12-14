# frozen_string_literal: true

module WalletStamps
  class ReadjustJob < ApplicationJob
    queue_as :low_priority

    unique :until_executed, on_conflict: :log, lock_ttl: 2.hours

    retry_on BaseService::LockAcquisitionFailure,
      BaseLockService::FailedToAcquireLock,
      attempts: MAX_LOCK_RETRY_ATTEMPTS,
      wait: random_lock_retry_delay

    def perform(customer)
      return unless customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)

      Customers::RefreshWalletsService.call!(customer:, arm: false)

      WalletStamps::Readjustments::PlanService.call!(customer:)
    end
  end
end
