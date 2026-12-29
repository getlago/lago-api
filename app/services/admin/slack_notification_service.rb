# frozen_string_literal: true

module Admin
  class SlackNotificationService < ::BaseService
    Result = BaseResult

    class DeliveryError < StandardError; end

    def initialize(audit_log:)
      @audit_log = audit_log
      super()
    end

    def call
      webhook_url = ENV.fetch("CS_ADMIN_SLACK_WEBHOOK_URL", nil)
      return result if webhook_url.blank?

      payload = build_payload
      LagoHttpClient::Client.new(webhook_url, open_timeout: 5, read_timeout: 10, write_timeout: 10)
        .post_with_response(payload, {})

      result
    rescue LagoHttpClient::HttpError => e
      message = "Slack notification failed for audit log #{audit_log.id}: HTTP #{e.error_code}"
      if e.error_code.to_i == 429 || e.error_code.to_i >= 500
        raise DeliveryError, message, cause: nil
      end

      result.service_failure!(code: "slack_notification_failed", message:)
    rescue *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES => e
      raise DeliveryError, "Slack notification failed for audit log #{audit_log.id}: #{e.class}", cause: nil
    end

    private

    attr_reader :audit_log

    def build_payload
      {
        blocks: [
          {
            type: "section",
            text: {
              type: "mrkdwn",
              text: message_text
            }
          }
        ]
      }
    end

    def message_text
      if audit_log.deletion_requested?
        purge_at = OrganizationDeletionRequest.find_by(id: audit_log.feature_key)&.purge_at&.to_date
        "[🗑️ Deletion requested] #{deletion_subject} by #{escape_mrkdwn(audit_log.actor_email)}, purge on #{purge_at}, reason: \"#{escape_mrkdwn(audit_log.reason)}\""
      elsif audit_log.deletion_retried?
        "[🔁 Deletion retried] #{deletion_subject} by #{escape_mrkdwn(audit_log.actor_email)}, reason: \"#{escape_mrkdwn(audit_log.reason)}\""
      elsif audit_log.org_deactivated? || audit_log.org_reactivated?
        "[#{emoji} Organization #{action_text}] *#{escape_mrkdwn(audit_log.organization.name)}*#{sandbox_lock_text} by #{escape_mrkdwn(audit_log.actor_email)} — reason: \"#{escape_mrkdwn(audit_log.reason)}\""
      elsif audit_log.sandbox_linked?
        production = Organization.find_by(id: audit_log.feature_key)
        "[#{emoji} Sandbox linked] *#{escape_mrkdwn(audit_log.organization.name)}* is now the sandbox of *#{escape_mrkdwn(production&.name)}* by #{escape_mrkdwn(audit_log.actor_email)}, reason: \"#{escape_mrkdwn(audit_log.reason)}\""
      elsif audit_log.feature_type == "organization" && audit_log.organization.sandbox?
        "[#{emoji} Sandbox created] *#{escape_mrkdwn(audit_log.organization.name)}* for *#{escape_mrkdwn(audit_log.organization.production_organization&.name)}* by #{escape_mrkdwn(audit_log.actor_email)}, reason: \"#{escape_mrkdwn(audit_log.reason)}\""
      elsif audit_log.feature_type == "organization"
        "[#{emoji} Organization created] *#{escape_mrkdwn(audit_log.organization.name)}* by #{escape_mrkdwn(audit_log.actor_email)} — reason: \"#{escape_mrkdwn(audit_log.reason)}\""
      else
        "[#{emoji} #{escape_mrkdwn(audit_log.feature_key)} #{action_text}] on *#{escape_mrkdwn(audit_log.organization.name)}*#{mirrored_text} by #{escape_mrkdwn(audit_log.actor_email)} — reason: \"#{escape_mrkdwn(audit_log.reason)}\""
      end
    end

    # Ids only, never names: the message stays in the channel after the organization is purged.
    def deletion_subject
      sandbox = audit_log.organization.sandbox_organization
      sandbox_text = sandbox ? " and its sandbox `#{sandbox.id}`" : ""

      "organization `#{audit_log.organization_id}`#{sandbox_text} (request `#{audit_log.feature_key}`)"
    end

    # The audit row keeps the deactivation reason as its feature key, so the message still reads right once the
    # organization changed again.
    # The job runs right after the change, so the sandbox it reads is the one the change locked or unlocked.
    def sandbox_lock_text
      if !::Organization.deactivation_locks_sandbox?(audit_log.feature_key) || !audit_log.organization.sandbox_organization
        ""
      elsif audit_log.org_deactivated?
        " (sandbox locked too)"
      else
        " (sandbox unlocked too)"
      end
    end

    def mirrored_text
      return "" if audit_log.batch_id.blank?

      sandbox_rows = CsAdminAuditLog.where(batch_id: audit_log.batch_id, created_at: audit_log.created_at..)
        .where(organization_id: Organization.where(production_organization_id: audit_log.organization_id).select(:id))
      sandbox = mirror_rows(sandbox_rows).first&.organization
      sandbox ? " (mirrored to *#{escape_mrkdwn(sandbox.name)}*)" : ""
    end

    def mirror_rows(sandbox_rows)
      # A pair is created in one batch, and the sandbox gets only its creation row: it stands for the settings the
      # sandbox copied.
      return sandbox_rows.where(action: :org_created, feature_type: "organization") if audit_log.org_created?

      # A rollback shares the batch of the entry it reverts, as do the other rollbacks of that batch: only the sandbox
      # row of this feature, written with this entry or after it, is its mirror.
      sandbox_rows.where(feature_type: audit_log.feature_type, feature_key: audit_log.feature_key)
    end

    def escape_mrkdwn(value)
      value.to_s
        .gsub("&", "&amp;")
        .gsub("<", "&lt;")
        .gsub(">", "&gt;")
        .gsub(/\s+/, " ")
    end

    def emoji
      if audit_log.toggle_on? || audit_log.org_created? || audit_log.sandbox_linked? || audit_log.org_reactivated?
        "✅"
      else
        "❌"
      end
    end

    def action_text
      case audit_log.action
      when "toggle_on" then "enabled"
      when "toggle_off" then "disabled"
      when "org_created" then "set on new org"
      when "rollback" then "rolled back"
      when "org_deactivated" then "deactivated"
      when "org_reactivated" then "reactivated"
      end
    end
  end
end
