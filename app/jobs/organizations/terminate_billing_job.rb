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

    # A termination can fail for a while (a tax call still pending, a provider error on the final invoice), and the
    # organization stays closed whatever happens: retry for about a day and a half, as a rerun only finds what is live.
    retry_on BaseService::FailedResult, LagoHttpClient::HttpError, wait: :polynomially_longer, attempts: 15, jitter: 0.75
    # Declared last, so it takes precedence over the failure it inherits from.
    retry_on BaseService::LockAcquisitionFailure, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

    def perform(organization)
      Organizations::TerminateBillingService.call!(organization:)
    end
  end
end
