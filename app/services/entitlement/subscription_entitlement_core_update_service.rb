# frozen_string_literal: true

module Entitlement
  # Sets the overrides of one feature on a subscription.
  class SubscriptionEntitlementCoreUpdateService < BaseService
    include ::Entitlement::Concerns::CreateOrUpdateConcern
    include ::Entitlement::Concerns::OverrideOwnerConcern
    include ::Entitlement::Concerns::OverrideWritesConcern

    Result = BaseResult

    def initialize(owner:, plan:, feature:, plan_entitlement:, sub_entitlement:, privilege_params:, partial:)
      @owner = owner
      @plan = plan
      @feature = feature
      @plan_entitlement = plan_entitlement
      @sub_entitlement = sub_entitlement
      @privilege_params = privilege_params.to_h.with_indifferent_access
      @partial = partial
      super
    end

    # This inner service is used to update a single entitlement
    # It intentionally doesn't add any activity log entries, doesn't return any data, doesn't send any webhooks
    # The outer services will handle that
    def call
      return result.not_found_failure!(resource: "feature") unless feature

      ActiveRecord::Base.transaction do
        process_single_entitlement
      end

      result
    end

    private

    attr_reader :owner, :plan, :feature, :plan_entitlement, :sub_entitlement, :privilege_params, :partial
    delegate :organization, to: :owner
    alias_method :partial?, :partial

    def full?
      !partial?
    end

    def owner_key
      :subscription
    end

    def override_owner
      owner
    end

    # The caller gets the ActiveRecord::RecordInvalid of an invalid value.
    def save_value!(_privilege)
      yield
    end

    def process_single_entitlement
      if plan_entitlement.nil? && sub_entitlement.nil?
        delete_feature_entitlement_removals
        create_entitlement_and_values_for_owner
      elsif plan_entitlement && privilege_params_same_as_plan?(plan_entitlement)
        restore_plan_default(sub_entitlement)
      else
        delete_feature_entitlement_removals

        sub_entitlement = self.sub_entitlement || create_entitlement_for_owner
        remove_missing_entitlement_values(plan_entitlement, sub_entitlement) if full?
        update_values_for_owner(plan_entitlement, sub_entitlement)
      end
    end

    def remove_missing_entitlement_values(plan_entitlement, sub_entitlement)
      plan_privilege_codes = plan_entitlement&.values&.map { it.privilege.code }
      sub_privilege_codes = sub_entitlement&.values&.map { it.privilege.code }
      privilege_codes_to_remove = ((plan_privilege_codes.to_a + sub_privilege_codes.to_a) - privilege_params.keys).uniq

      privilege_codes_to_remove.each do |privilege_code|
        sub_val = sub_entitlement&.values&.find { it.privilege.code == privilege_code }
        sub_val&.discard!
        plan_val = plan_entitlement&.values&.find { it.privilege.code == privilege_code }

        if plan_val && !SubscriptionFeatureRemoval.where(organization:, privilege: plan_val.privilege, **owner_attributes).exists?
          SubscriptionFeatureRemoval.create!(organization:, privilege: plan_val.privilege, **owner_attributes)
        end
      end
    end
  end
end
