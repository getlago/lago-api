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
      # so no removal is stored for a deleted feature. lock! reloads unscoped, hence the discarded? check. With `path:`,
      # the failure is on the entry of the request (EntryPathConcern).
      def lock_feature_for_contract_removal!(feature, path: nil)
        feature&.lock!("FOR KEY SHARE")
        if feature.nil? || feature.discarded?
          path ? not_found_at!(path, "feature") : result.not_found_failure!(resource: "feature").raise_if_error!
        end
      end

      def discard_privilege_removals(organization_id, privilege_ids)
        now = Time.current
        feature_removals(organization_id)
          .where(entitlement_privilege_id: privilege_ids)
          .update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
      end

      def discard_contract_privilege_value(contract_entitlement, privilege)
        contract_entitlement.values.where(privilege:).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      end

      # A contract stores a removal only when its plan sets the value. The unique index keeps one removal per privilege.
      def add_contract_privilege_removal_if_value_is_in_plan(contract, feature, privilege)
        plan_entitlements = contract_plan_entitlements(contract).where(feature:)

        if EntitlementValue.where(entitlement: plan_entitlements, privilege:).exists?
          SubscriptionFeatureRemoval.insert_all( # rubocop:disable Rails/SkipsModelValidations
            [{organization_id: contract.organization_id, contract_id: contract.id, entitlement_privilege_id: privilege.id}],
            unique_by: :idx_unique_privilege_removal_per_contract
          )
        end
      end
    end
  end
end
