# frozen_string_literal: true

module Admin
  # Sets a failed organization deletion request back to pending, for a CS admin: the hourly clock then starts its purge
  # again. The request keeps its `deleted_counts`, so the purge disconnects the integrations again only when no row was
  # deleted yet, and its `last_error` until the purge starts again, without its count of temporary failures, so the
  # retry gets the full count. `failed_at` is cleared, so the request shows only its current attempt: the
  # `deletion_retried` audit log keeps the history. A request that failed because unsettled billing held its
  # purge past its limit is refused while it still does (`deletion_request_on_hold`): it would fail again within the
  # hour, so the billing is settled first. The exception is an unsent refund, which nothing may ever send:
  # the retry of a request that failed on it waives that hold, and the refund is lost with the purge. A request whose production organization is gone is refused too:
  # its purge would fail again, and the retry could not be audited on any organization.
  class RetryOrganizationDeletionService < ::BaseService
    include OrganizationDeletionAuditLogs

    Result = BaseResult[:deletion_request]

    def initialize(actor:, deletion_request:, reason:)
      @actor = actor
      @deletion_request = deletion_request
      @reason = reason
      super()
    end

    def call
      return result.not_found_failure!(resource: "deletion_request") unless deletion_request

      ActiveRecord::Base.transaction do
        # Read under the lock: the purge job writes the status under the same row lock.
        deletion_request.lock!
        next result.single_validation_failure!(field: :status, error_code: "deletion_request_not_failed") unless deletion_request.failed?
        deletion_request.refund_hold_waived_at ||= Time.current if failed_on_refund?
        next result.single_validation_failure!(field: :status, error_code: "deletion_request_on_hold") if held_past_limit?

        production = Organization.find_by(id: deletion_request.organization_id)
        next result.not_found_failure!(resource: "organization") unless production

        last_error = deletion_request.last_error&.except("temporary_failures")
        deletion_request.update!(status: :pending, failed_at: nil, last_error:)
        deletion_audit_logs!([production, production.sandbox_organization].compact, deletion_request, action: :deletion_retried)

        result.deletion_request = deletion_request
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :actor, :deletion_request, :reason

    # Only once CS was told that the refund was not sent. When another failure hid it, the retried request fails on it.
    def failed_on_refund?
      deletion_request.last_error.to_h["reason"] == "refund_pending"
    end

    def held_past_limit?
      reason = deletion_request.hold_reason
      reason.present? && reason != "refund_pending" && deletion_request.hold_limit_passed?(reason)
    end
  end
end
