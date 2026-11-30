# frozen_string_literal: true

module Entitlement
  # Removes a feature from a contract. A contract logs contract_entitlement.deleted only.
  class ContractFeatureRemoveService < BaseService
    include Concerns::OwnerLockConcern
    include Concerns::OverrideOwnerConcern
    include Concerns::ContractEntitlementEventsConcern
    include Concerns::ContractRemovalsConcern

    # entitlement: the feature as it applied to the contract before the removal.
    Result = BaseResult[:feature_code, :entitlement]

    def initialize(contract:, feature_code:)
      @contract = contract
      @feature_code = feature_code
      super
    end

    def call
      # The feature is looked up under the lock, so a contract that cannot be edited refuses any feature code.
      return result.not_found_failure!(resource: "contract") unless contract

      ActiveRecord::Base.transaction do
        lock_contract!(contract)
        lock_feature_for_contract_removal!(feature)
        find_contract_entitlement!
        delete_contract_entitlement_if_exists
        delete_privilege_removals_if_exists
        add_feature_removal_if_feature_is_in_plan
        send_contract_entitlement_deleted_events
      end

      result.feature_code = feature_code
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :contract, :feature_code
    delegate :organization, to: :contract

    # Read under the contract lock, so that of two concurrent removals the second one finds nothing.
    # A feature that does not apply to the contract (never granted or already removed) is not found.
    def find_contract_entitlement!
      result.entitlement = SubscriptionEntitlement.for_contract_feature(contract, feature)
      result.not_found_failure!(resource: "feature").raise_if_error! unless result.entitlement
    end

    def send_contract_entitlement_deleted_events
      return unless render_contract_entitlement_events?(contract)

      send_contract_entitlement_events(contract, [[render_contract_entitlement(result.entitlement), nil]])
    end

    def feature
      @feature ||= organization.features.find_by(code: feature_code)
    end

    def delete_contract_entitlement_if_exists
      entitlement = contract.entitlements.find_by(feature:)
      return unless entitlement
      entitlement.values.update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
      entitlement.discard!
    end

    def delete_privilege_removals_if_exists
      contract.entitlement_removals.where(privilege: feature.privileges).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations
    end

    def add_feature_removal_if_feature_is_in_plan
      return unless contract_plan_entitlements(contract).where(entitlement_feature_id: feature.id).exists?

      SubscriptionFeatureRemoval.insert_all( # rubocop:disable Rails/SkipsModelValidations
        [{organization_id: organization.id, contract_id: contract.id, entitlement_feature_id: feature.id}],
        unique_by: :idx_unique_feature_removal_per_contract
      )
    end
  end
end
