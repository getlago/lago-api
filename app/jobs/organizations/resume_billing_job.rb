# frozen_string_literal: true

module Organizations
  # `Clock::ResumeOrganizationsBillingJob` enqueues it again while the pause is not settled, so it needs no other retry.
  class ResumeBillingJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_BILLING"])
        :billing
      else
        :default
      end
    end

    unique :until_executed, on_conflict: :log, lock_ttl: 4.hours

    retry_on BaseLockService::FailedToAcquireLock, BaseService::LockAcquisitionFailure,
      attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

    def perform(billing_pause)
      Organizations::ResumeBillingService.call!(billing_pause:)
    end
  end
end
