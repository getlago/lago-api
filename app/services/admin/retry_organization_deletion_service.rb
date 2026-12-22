# frozen_string_literal: true

module Admin
  # Sets a failed organization deletion request back to pending, for a CS admin: the hourly clock then starts its purge
  # again. The request keeps its `deleted_counts`, so the purge disconnects the integrations again only when no row was
  # deleted yet, and its `last_error` until the purge starts again, without its count of temporary failures, so the
  # retry gets the full count. `failed_at` is cleared, so the request shows only its current attempt: the
  # `deletion_retried` audit log keeps the history. A request that failed because an invoice or a payment held its
  # purge past `HOLD_LIMIT` is refused while it still does (`deletion_request_on_hold`): it would fail again within the
  # hour, so CS settles the invoice or payment first. A request whose production organization is gone is refused too:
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
        next result.single_validation_failure!(field: :status, error_code: "deletion_request_on_hold") if held_past_limit?

        production = Organization.find_by(id: deletion_request.organization_id)
        next result.not_found_failure!(resource: "organization") unless production

        last_error = deletion_request.last_error&.except("temporary_failures")
        # A new window for the ClickHouse step, unless it has ended.
        deletion_request.update!(status: :pending, failed_at: nil, last_error:, clickhouse_started_at: nil)
        deletion_audit_logs!([production, production.sandbox_organization].compact, deletion_request, action: :deletion_retried)

        result.deletion_request = deletion_request
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :actor, :deletion_request, :reason

    def held_past_limit?
      Time.current >= deletion_request.purge_at + OrganizationDeletionRequests::PurgeService::HOLD_LIMIT &&
        deletion_request.hold_reason.present?
    end
  end
end
