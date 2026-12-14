# frozen_string_literal: true

module Organizations
  # Reactivates an organization that CS deactivated, and records it in the CS admin audit log. It always opens as
  # active, whatever its status before: CS decides whether it should first wait for a payment method. The reason and
  # note are cleared; the audit log keeps them.
  class ReactivateService < BaseService
    Result = BaseResult[:organization, :audit_log]

    def initialize(organization:, actor:, note: nil)
      @organization = organization
      @actor = actor
      @note = note.presence&.strip
      super
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization
      if note.present? && note.length > Organization::DEACTIVATION_NOTE_MAX_LENGTH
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

      # Skips the other validations, so a row that a later release made invalid still reopens, as in ActivateService,
      # but keeps the callbacks that record the change in the audit trail.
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
        reason: ["Reactivated", note].compact.join(": ")
      )
      result.organization = organization

      after_commit do
        ApiKeys::CacheService.expire_all_cache(organization)
        expire_sandbox_cache(reason)
        Rails.logger.info("Organization #{organization.id} reactivated")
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
