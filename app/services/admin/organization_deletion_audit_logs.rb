# frozen_string_literal: true

module Admin
  # The CS audit rows of a deletion request: one on each organization, so the change shows in both histories, in one
  # batch, and one Slack notification after commit, for the first row. Expects `actor` and `reason` readers.
  module OrganizationDeletionAuditLogs
    private

    def deletion_audit_logs!(organizations, deletion_request, action:)
      batch_id = SecureRandom.uuid
      rows = organizations.map do |organization|
        CsAdminAuditLog.create!(
          actor_user: actor,
          actor_email: actor.email,
          action:,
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
