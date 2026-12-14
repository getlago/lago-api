# frozen_string_literal: true

module Entitlement
  # Removes a privilege value from a subscription.
  class SubscriptionFeaturePrivilegeRemoveService < BaseService
    include Concerns::OwnerLockConcern
    include Concerns::OverrideOwnerConcern
    include Concerns::FeatureRemovalsConcern

    Result = BaseResult[:feature_code, :privilege_code]

    def initialize(owner:, feature_code:, privilege_code:)
      @owner = owner
      @feature_code = feature_code
      @privilege_code = privilege_code
      super
    end

    activity_loggable(
      action: "subscription.updated",
      record: -> { owner },
      condition: -> { owner.present? }
    )

    def call
      return result.not_found_failure!(resource: "subscription") unless owner
      return result.not_found_failure!(resource: "feature") unless feature
      return result.not_found_failure!(resource: "privilege") unless privilege

      ActiveRecord::Base.transaction do
        lock_subscription!(owner)
        lock_feature_for_removal!(feature)
        # A privilege delete holds the feature lock, so the privilege read before it may be discarded since.
        result.not_found_failure!(resource: "privilege").raise_if_error! if privilege.reload.discarded?
        delete_subscription_entitlement_value_if_exists
        add_privilege_removal_if_privilege_is_in_plan
      end

      SendWebhookJob.perform_after_commit("subscription.updated", owner)

      result.feature_code = feature_code
      result.privilege_code = privilege_code
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :owner, :feature_code, :privilege_code
    delegate :organization, to: :owner

    def feature
      @feature ||= organization.features.find_by(code: feature_code)
    end

    def privilege
      @privilege ||= organization.privileges.find_by(code: privilege_code, feature:)
    end

    def delete_subscription_entitlement_value_if_exists
      entitlement = owner.entitlements.find_by(feature: feature)
      if entitlement
        entitlement.values.where(privilege:).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      end
    end

    # A subscription stores a removal when its plan grants the feature, even without a value for the privilege.
    def add_privilege_removal_if_privilege_is_in_plan
      return unless subscription_plan_entitlements(owner).where(feature:).exists?

      SubscriptionFeatureRemoval.insert_all( # rubocop:disable Rails/SkipsModelValidations
        [{organization_id: organization.id, subscription_id: owner.id, entitlement_privilege_id: privilege.id}],
        unique_by: :idx_unique_privilege_removal_per_subscription
      )
    end
  end
end
