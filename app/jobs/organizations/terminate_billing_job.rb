# frozen_string_literal: true

module Organizations
  class TerminateBillingJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_BILLING"])
        :billing
      else
        :default
      end
    end

    unique :until_executed, on_conflict: :log

    retry_on BaseService::LockAcquisitionFailure, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

    def perform(organization)
      Organizations::TerminateBillingService.call!(organization:)
    end
  end
end
