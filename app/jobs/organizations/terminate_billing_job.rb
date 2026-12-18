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

    # A termination can fail for a while (a tax call still pending, a provider error on the final invoice, a stale row),
    # and the organization stays closed whatever happens: retry for about a day and a half, as a rerun only finds what
    # is still live. Once the retries are spent, CS is told, and the error raises again for the error tracker.
    retry_on StandardError, wait: :polynomially_longer, attempts: 15, jitter: 0.75 do |job, error|
      notify_termination_failed(job.arguments.first, error)
      raise error
    end
    # Declared last, so it takes precedence over the failure it inherits from, and tells CS too once its retries are spent.
    retry_on BaseService::LockAcquisitionFailure, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay do |job, error|
      notify_termination_failed(job.arguments.first, error)
      raise error
    end

    def self.notify_termination_failed(organization, error)
      # The request belongs to the production, the sandbox's included.
      deletion_request = (organization.production_organization || organization).deletion_request
      return unless deletion_request

      OrganizationDeletionRequests::NotifyJob.perform_later(deletion_request.id, "termination_failed", organization.id, error.class.name)
    end
    private_class_method :notify_termination_failed

    def perform(organization)
      Organizations::TerminateBillingService.call!(organization:)
    end
  end
end
