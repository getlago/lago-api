# frozen_string_literal: true

module Organizations
  # CS deactivates a production organization and the audit log keeps why. A sandbox is never deactivated: it is locked
  # with its production through `Organization#sandbox_locked?`.
  class DeactivateService < BaseService
    Result = BaseResult[:organization, :audit_log]

    def initialize(organization:, actor:, reason:, note: nil)
      @organization = organization
      @actor = actor
      @reason = reason.to_s
      @note = note.presence&.strip
      super
    end

    def call
      # With self-serve off every organization reads active, so a stored deactivation would change nothing.
      return result.forbidden_failure!(code: "self_serve_disabled") unless Lago::SelfServe.enabled?
      return result.not_found_failure!(resource: "organization") unless organization
      return result.validation_failure!(errors: {reason: ["value_is_invalid"]}) unless valid_reason?
      return result.validation_failure!(errors: {note: ["value_is_mandatory"]}) if reason == "other" && note.blank?
      return result.validation_failure!(errors: {note: ["value_is_too_long"]}) if note_too_long?

      ActiveRecord::Base.transaction do
        # Reloads the row, so the checks below read what another transaction committed while this one waited.
        organization.lock!(SandboxLockService::LOCK_MODE)

        if organization.sandbox?
          result.forbidden_failure!(code: "sandbox_cannot_be_deactivated")
        elsif organization.activation_status_deactivated?
          result.forbidden_failure!(code: "organization_already_deactivated")
        else
          deactivate!
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :organization, :actor, :reason, :note

    def valid_reason?
      Organization::DEACTIVATION_REASONS.value?(reason)
    end

    def note_too_long?
      note.present? && note.length > Organization::DEACTIVATION_NOTE_MAX_LENGTH
    end

    def deactivate!
      was_open = organization.activation_status_active?
      organization.assign_attributes(
        activation_status: Organization::ACTIVATION_STATUSES[:deactivated],
        deactivation_reason: reason,
        deactivation_note: note,
        deactivated_at: Time.current,
        deactivated_by_user: actor
      )
      # Skips the other validations so a row a later release made invalid still shuts at once; callbacks still run.
      organization.save!(validate: false)

      result.audit_log = CsAdminAuditLog.create!(
        actor_user: actor,
        actor_email: actor.email,
        action: :org_deactivated,
        organization:,
        feature_type: :organization,
        feature_key: reason,
        before_value: was_open,
        after_value: false,
        reason: [deactivation_text(was_open), note].compact.join(": ")
      )
      result.organization = organization

      # The REST gate trusts the API key cache: clear it once the new status is visible to other requests.
      after_commit do
        ApiKeys::CacheService.expire_all_cache(organization)
        expire_sandbox_cache(reason)
        Rails.logger.info("Organization #{organization.id} deactivated for #{reason}")
        ::Admin::SlackNotificationJob.perform_later(result.audit_log.id)
      end
    end

    # Names the earlier status when it was not open, since reactivation always reopens as active.
    def deactivation_text(was_open)
      text = "Deactivated (#{reason.humanize(capitalize: false)})"
      was_open ? text : "#{text}, was waiting for a payment method"
    end

    # Its sandbox is locked or unlocked with it for some reasons, and its gate reads the sandbox's cache too.
    def expire_sandbox_cache(reason)
      return unless Organization.deactivation_locks_sandbox?(reason)

      sandbox = organization.sandbox_organization
      ApiKeys::CacheService.expire_all_cache(sandbox) if sandbox
    end
  end
end
