# frozen_string_literal: true

module Entitlement
  module Concerns
    # A delete of a feature or a privilege discards its removals of every owner (subscription or contract).
    # The removal writes rely on `contract_plan_entitlements` and `discarded_columns` of OverrideOwnerConcern.
    module FeatureRemovalsConcern
      extend ActiveSupport::Concern

      private

      def feature_removals(organization_id)
        SubscriptionFeatureRemoval.where(organization_id:)
      end

      # FOR KEY SHARE waits for a feature or privilege delete in progress, which discards its removals of every owner,
      # so no removal is stored for a deleted feature. lock! reloads unscoped, hence the discarded? check.
      def lock_feature_for_removal!(feature)
        feature&.lock!("FOR KEY SHARE")
        result.not_found_failure!(resource: "feature").raise_if_error! if feature.nil? || feature.discarded?
      end

      def discard_privilege_removals(organization_id, privilege_ids)
        now = Time.current
        feature_removals(organization_id)
          .where(entitlement_privilege_id: privilege_ids)
          .update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
      end

      # Returns the number of values discarded.
      def discard_contract_privilege_value(contract_entitlement, privilege)
        contract_entitlement.values.where(privilege:).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      end

      # Unlike discard_privilege_removals, discards the removal of one contract only: other owners keep theirs.
      # Returns the number of removals discarded.
      def discard_contract_privilege_removal(contract, privilege)
        SubscriptionFeatureRemoval
          .where(organization_id: contract.organization_id, contract_id: contract.id, entitlement_privilege_id: privilege.id)
          .update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      end

      # A contract stores a removal only when its plan sets the value. The unique index keeps one removal per privilege.
      def add_contract_privilege_removal_if_value_is_in_plan(contract, feature, privilege)
        if contract_plan_sets_value?(contract, feature, privilege)
          SubscriptionFeatureRemoval.insert_all( # rubocop:disable Rails/SkipsModelValidations
            [{organization_id: contract.organization_id, contract_id: contract.id, entitlement_privilege_id: privilege.id}],
            unique_by: :idx_unique_privilege_removal_per_contract
          )
        end
      end

      def contract_plan_sets_value?(contract, feature, privilege)
        EntitlementValue.where(entitlement: contract_plan_entitlements(contract).where(feature:), privilege:).exists?
      end
    end
  end
end
