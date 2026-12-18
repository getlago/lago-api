# frozen_string_literal: true

module Admin
  # Requests the GDPR deletion of an organization for a CS admin. Nothing is deleted here: the organization and its
  # sandbox are closed from now on, their billing is terminated after commit, and the purge runs once `purge_at` has
  # passed. A request cannot be canceled.
  class RequestOrganizationDeletionService < ::BaseService
    include OrganizationDeletionAuditLogs

    Result = BaseResult[:organization, :deletion_request]

    def initialize(actor:, organization:, organization_name:, reason:)
      @actor = actor
      @organization = organization
      @organization_name = organization_name
      @reason = reason
      super()
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization
      # Retyped by hand, so a deletion never starts from the wrong row of a list.
      unless organization_name == organization.name
        return result.single_validation_failure!(field: :organization_name, error_code: "value_does_not_match")
      end

      ActiveRecord::Base.transaction do
        # Refuses a sandbox with `sandbox_managed_by_production`: it is deleted with its production.
        lock = ::Organizations::SandboxLockService.call!(organization:, lock_sandbox: true)
        sandbox = lock.sandbox_organization
        requested_at = Time.current

        deletion_request = OrganizationDeletionRequest.create!(
          organization_id: organization.id,
          status: :pending,
          purge_at: requested_at + OrganizationDeletionRequest::PURGE_DELAY,
          requested_by_user: actor,
          reason:
        )
        organizations = [organization, sandbox].compact
        organizations.each { close(it, requested_at) }
        deletion_audit_logs!(organizations, deletion_request, action: :deletion_requested)

        after_commit do
          organizations.each do
            # The REST gate trusts the API key cache: clear it once the request is visible to other requests.
            ApiKeys::CacheService.expire_all_cache(it)
            ::Organizations::TerminateBillingJob.perform_later(it)
          end
        end

        result.organization = organization
        result.deletion_request = deletion_request
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, "index_organization_deletion_requests_on_organization_id" => :organization)
    end

    private

    attr_reader :actor, :organization, :organization_name, :reason

    def close(organization, requested_at)
      # Skips the validations, so a row that a later release made invalid is still closed, but keeps the callbacks
      # that record the change in the audit trail. The lock reloaded the row: nothing else is dirty.
      organization.update_attribute(:deletion_requested_at, requested_at) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
