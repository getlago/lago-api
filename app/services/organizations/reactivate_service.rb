# frozen_string_literal: true

module Organizations
  # Reopens an organization CS deactivated, always as active: CS decides on a payment method, and the audit log keeps
  # the earlier status and reason.
  class ReactivateService < BaseService
    Result = BaseResult[:organization, :audit_log]

    def initialize(organization:, actor:, note:)
      @organization = organization
      @actor = actor
      @note = note.presence&.strip
      super
    end

    def call
      return result.forbidden_failure!(code: "self_serve_disabled") unless Lago::SelfServe.enabled?
      return result.not_found_failure!(resource: "organization") unless organization
      return result.validation_failure!(errors: {note: ["value_is_mandatory"]}) if note.blank?
      if note.length > Organization::DEACTIVATION_NOTE_MAX_LENGTH
        return result.validation_failure!(errors: {note: ["value_is_too_long"]})
      end

      ActiveRecord::Base.transaction do
        organization.lock!(SandboxLockService::LOCK_MODE)

        if organization.activation_status_deactivated?
          reactivate!
        else
          result.forbidden_failure!(code: "organization_not_deactivated")
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :organization, :actor, :note

    def reactivate!
      reason = organization.deactivation_reason
      billing_pauses = create_billing_pauses(reason)

      # Skips the other validations so a row a later release made invalid still reopens; callbacks still run.
      organization.assign_attributes(
        activation_status: Organization::ACTIVATION_STATUSES[:active],
        deactivation_reason: nil,
        deactivation_note: nil,
        deactivated_at: nil,
        deactivated_by_user_id: nil
      )
      organization.save!(validate: false)

      result.audit_log = CsAdminAuditLog.create!(
        actor_user: actor,
        actor_email: actor.email,
        action: :org_reactivated,
        organization:,
        feature_type: :organization,
        feature_key: reason,
        before_value: false,
        after_value: true,
        reason: "Reactivated: #{note}"
      )
      result.organization = organization

      after_commit do
        ApiKeys::CacheService.expire_all_cache(organization)
        expire_sandbox_cache(reason)
        Rails.logger.info("Organization #{organization.id} reactivated")
        ::Admin::SlackNotificationJob.perform_later(result.audit_log.id)
        billing_pauses.each { ResumeBillingJob.perform_later(it) }
      end
    end

    # Saved with the new status, so no billing clock sees the organization open before its pause is settled.
    def create_billing_pauses(reason)
      paused = [organization]
      paused << organization.sandbox_organization if Organization.deactivation_locks_sandbox?(reason)
      started_at = organization.deactivated_at
      # The clocks of two servers can differ by a little.
      ended_at = [Time.current, started_at].max

      paused.compact.map { it.billing_pauses.create!(started_at:, ended_at:) }
    end

    # Its sandbox is locked or unlocked with it for some reasons, and its gate reads the sandbox's cache too.
    def expire_sandbox_cache(reason)
      return unless Organization.deactivation_locks_sandbox?(reason)

      sandbox = organization.sandbox_organization
      ApiKeys::CacheService.expire_all_cache(sandbox) if sandbox
    end
  end
end
