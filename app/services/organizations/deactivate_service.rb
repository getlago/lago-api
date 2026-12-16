# frozen_string_literal: true

module Organizations
  # Deactivates a production organization for a CS admin, with a reason from `Organization::DEACTIVATION_REASONS`, and
  # records it in the CS admin audit log. A sandbox is never deactivated: it follows its production through
  # `Organization#sandbox_locked?`.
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
      organization.assign_attributes(
        activation_status: Organization::ACTIVATION_STATUSES[:deactivated],
        deactivation_reason: reason,
        deactivation_note: note,
        deactivated_at: Time.current,
        deactivated_by_user: actor
      )
      # The inputs are checked above and the row's check constraints back them. The other validations are skipped, so
      # a row that a later release made invalid can still be shut at once (fraud cannot wait for a cleanup), while the
      # callbacks still record the change in the audit trail.
      organization.save!(validate: false)

      result.audit_log = CsAdminAuditLog.create!(
        actor_user: actor,
        actor_email: actor.email,
        action: :org_deactivated,
        organization:,
        feature_type: :organization,
        feature_key: reason,
        before_value: true,
        after_value: false,
        reason: ["Deactivated (#{reason.humanize(capitalize: false)})", note].compact.join(": ")
      )
      result.organization = organization

      # The REST gate trusts the API key cache: clear it once the new status is visible to other requests.
      after_commit do
        ApiKeys::CacheService.expire_all_cache(organization)
        expire_sandbox_cache(reason)
        Rails.logger.info("Organization #{organization.id} deactivated for #{reason}")
      end
    end

    # Its sandbox is locked or unlocked with it for some reasons, and its gate reads the sandbox's cache too.
    def expire_sandbox_cache(reason)
      return unless Organization.deactivation_locks_sandbox?(reason)

      sandbox = organization.sandbox_organization
      ApiKeys::CacheService.expire_all_cache(sandbox) if sandbox
    end
  end
end
