# frozen_string_literal: true

module Entitlement
  module Concerns
    # A delete of a feature or a privilege discards its removals of every owner (subscription or contract).
    module FeatureRemovalsConcern
      extend ActiveSupport::Concern

      private

      def feature_removals(organization_id)
        SubscriptionFeatureRemoval.where(organization_id:)
      end

      # FOR KEY SHARE waits for a feature or privilege delete in progress, which discards its removals of every owner,
      # so no removal is stored for a deleted feature. lock! reloads unscoped, hence the discarded? check.
      def lock_feature_for_contract_removal!(feature)
        feature&.lock!("FOR KEY SHARE")
        result.not_found_failure!(resource: "feature").raise_if_error! if feature.nil? || feature.discarded?
      end

      def discard_privilege_removals(organization_id, privilege_ids)
        now = Time.current
        feature_removals(organization_id)
          .where(entitlement_privilege_id: privilege_ids)
          .update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
      end
    end
  end
end
