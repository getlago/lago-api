# frozen_string_literal: true

module Entitlement
  module Concerns
    # Serializes the entitlement writes of one plan, subscription or contract. Call a helper first, inside the transaction.
    # Lock order: the owner (plan, subscription or contract) first, then its features ordered by id. Never lock an owner after a feature.
    module OwnerLockConcern
      extend ActiveSupport::Concern

      PLAN_UNIQUE_INDEXES = {
        "idx_unique_feature_per_plan" => :feature,
        "idx_unique_feature_per_catalog_plan" => :feature,
        "idx_on_entitlement_privilege_id_entitlement_entitle_9d0542eb1a" => :privilege
      }.freeze

      CATALOG_PLAN_UNIQUE_INDEXES = {
        "idx_unique_feature_per_catalog_plan" => :feature,
        "idx_on_entitlement_privilege_id_entitlement_entitle_9d0542eb1a" => :privilege
      }.freeze

      SUBSCRIPTION_UNIQUE_INDEXES = {
        "idx_unique_feature_per_subscription" => :feature,
        "idx_unique_feature_removal_per_subscription" => :feature,
        "idx_unique_privilege_removal_per_subscription" => :privilege,
        "idx_on_entitlement_privilege_id_entitlement_entitle_9d0542eb1a" => :privilege
      }.freeze

      CONTRACT_UNIQUE_INDEXES = {
        "idx_unique_feature_per_contract" => :feature,
        "idx_unique_feature_removal_per_contract" => :feature,
        "idx_unique_privilege_removal_per_contract" => :privilege,
        "idx_on_entitlement_privilege_id_entitlement_entitle_9d0542eb1a" => :privilege
      }.freeze

      private

      # Locks a plan or a catalog plan. FOR NO KEY UPDATE does not conflict with the key-share locks that the inserts
      # of entitlements and values take on the plan through their foreign keys. lock! reloads unscoped, hence the discarded? check.
      # A caller that must wait for those inserts passes lock: "FOR UPDATE", and one that only references the plan passes
      # lock: "FOR KEY SHARE".
      def lock_plan!(plan, lock: "FOR NO KEY UPDATE")
        result.not_found_failure!(resource: "plan").raise_if_error! if plan.nil?

        plan.lock!(lock)
        result.not_found_failure!(resource: "plan").raise_if_error! if plan.discarded?
      end

      def plan_unique_indexes(plan)
        plan.is_a?(CatalogPlan) ? CATALOG_PLAN_UNIQUE_INDEXES : PLAN_UNIQUE_INDEXES
      end

      def lock_subscription!(subscription)
        subscription.lock!("FOR NO KEY UPDATE")
      end

      # Locks a contract and re-reads its status: only a live contract (draft, pending or active) takes entitlement writes.
      def lock_contract!(contract)
        contract.lock!("FOR NO KEY UPDATE")
        return if Contract::LIVE_STATUSES.include?(contract.status)

        result.single_validation_failure!(field: :base, error_code: "contract_not_editable").raise_if_error!
      end

      # A locked SELECT re-checks deleted_at on the version committed by the feature and privilege services, which
      # lock the feature FOR UPDATE. FOR SHARE locks do not block each other, so writes on other owners do not wait.
      # includes runs a separate query after the lock: a JOIN would lock the privileges too.
      # Returns the live features by code: the caller answers not found for a code that is missing.
      def lock_features!(codes)
        organization.features.where(code: codes).order(:id).lock("FOR SHARE").includes(:privileges).index_by(&:code)
      end
    end
  end
end
