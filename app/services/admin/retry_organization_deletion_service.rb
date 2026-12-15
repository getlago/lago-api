# frozen_string_literal: true

module Admin
  # Sets a failed organization deletion request back to pending, for a CS admin: the hourly clock then starts its purge
  # again. The request keeps its `deleted_counts`, so the purge disconnects the integrations again only when no row was
  # deleted yet, and its `last_error` until the purge starts again, without its count of temporary failures, so the
  # retry gets the full count. `failed_at` is cleared, so the request shows only its current attempt: the
  # `deletion_retried` audit log keeps the history.
  #
  # The `organizations:retry_deletion` rake task of self-hosted instances calls it without an actor: nothing is audited.
  class RetryOrganizationDeletionService < ::BaseService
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

        last_error = deletion_request.last_error&.except("temporary_failures")
        deletion_request.update!(status: :pending, failed_at: nil, last_error:)
        create_audit_logs! if actor

        result.deletion_request = deletion_request
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :actor, :deletion_request, :reason

    # A row on each organization still there, so the retry shows in both histories, and one Slack notification.
    def create_audit_logs!
      production = Organization.find_by(id: deletion_request.organization_id)
      organizations = [production, production&.sandbox_organization].compact
      batch_id = SecureRandom.uuid

      rows = organizations.map do |organization|
        CsAdminAuditLog.create!(
          actor_user: actor,
          actor_email: actor.email,
          action: :deletion_retried,
          organization:,
          feature_type: :organization,
          feature_key: deletion_request.id,
          before_value: false,
          after_value: true,
          reason:,
          batch_id:
        )
      end

      after_commit { Admin::SlackNotificationJob.perform_later(rows.first.id) } if rows.any?
    end
  end
end
