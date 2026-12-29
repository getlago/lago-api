# frozen_string_literal: true

module Entitlement
  class FeatureDestroyService < BaseService
    include Concerns::FeatureRemovalsConcern

    Result = BaseResult[:feature]

    def initialize(feature:)
      @feature = feature
      super
    end

    activity_loggable(
      action: "feature.deleted",
      record: -> { result.feature }
    )

    def call
      return result.not_found_failure!(resource: "feature") unless feature

      plans = []

      ActiveRecord::Base.transaction do
        # Serializes with Entitlement::PrivilegeCreateService, so no kept privilege is added to a discarded feature.
        feature.lock!
        return result.not_found_failure!(resource: "feature") if feature.discarded?

        # Read under the lock to include plans of writes committed while waiting, and before the
        # entitlements are discarded, as feature.plans goes through kept entitlements.
        plans = feature.plans.to_a
        discard_entitlements
        discard_removals
        feature.privileges.discard_all!
        feature.discard!
      end

      jobs = []
      plans.each do |plan|
        Utils::ActivityLog.produce_after_commit(plan, "plan.updated")
        jobs << SendWebhookJob.new("plan.updated", plan)
      end

      after_commit do
        ApplicationJob.perform_all_later(jobs)
        SendWebhookJob.perform_later("feature.deleted", feature)
      end

      result.feature = feature
      result
    end

    private

    attr_reader :feature

    # One UPDATE per table, as every plan, subscription and contract can hold an entitlement of the feature and
    # the feature stays locked meanwhile. The values go first: they are reached through the kept entitlements.
    def discard_entitlements
      now = Time.current
      EntitlementValue.where(entitlement: feature.entitlements).update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
      feature.entitlements.update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
    end

    def discard_removals
      now = Time.current
      removals = feature_removals(feature.organization_id)

      removals
        .where(entitlement_feature_id: feature.id)
        .or(removals.where(entitlement_privilege_id: feature.privileges.select(:id)))
        .update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
