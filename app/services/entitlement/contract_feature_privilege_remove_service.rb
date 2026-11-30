# frozen_string_literal: true

module Entitlement
  # Removes a privilege value from a contract. A contract logs contract_entitlement.updated only.
  class ContractFeaturePrivilegeRemoveService < BaseService
    include Concerns::OwnerLockConcern
    include Concerns::OverrideOwnerConcern
    include Concerns::ContractEntitlementEventsConcern
    include Concerns::ContractRemovalsConcern

    # entitlement: the feature as it applies to the contract after the removal.
    Result = BaseResult[:feature_code, :privilege_code, :entitlement]

    def initialize(contract:, feature_code:, privilege_code:)
      @contract = contract
      @feature_code = feature_code
      @privilege_code = privilege_code
      super
    end

    def call
      # The feature and privilege are looked up under the lock, so a contract that cannot be edited refuses any code.
      return result.not_found_failure!(resource: "contract") unless contract

      ActiveRecord::Base.transaction do
        lock_contract!(contract)
        lock_feature_for_contract_removal!(feature)
        # A privilege delete holds the feature lock, so the privilege read before it may be discarded since.
        result.not_found_failure!(resource: "privilege").raise_if_error! if privilege.nil? || privilege.reload.discarded?
        before_render = find_contract_entitlement_before!
        delete_contract_entitlement_value_if_exists
        add_privilege_removal_if_value_is_in_plan
        send_contract_entitlement_updated_events(before_render)
      end

      result.feature_code = feature_code
      result.privilege_code = privilege_code
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :contract, :feature_code, :privilege_code
    delegate :organization, to: :contract

    def feature
      @feature ||= organization.features.find_by(code: feature_code)
    end

    def privilege
      @privilege ||= organization.privileges.find_by(code: privilege_code, feature:)
    end

    def contract_entitlement
      SubscriptionEntitlement.for_contract_feature(contract, feature)
    end

    # Read under the contract lock, so that of two concurrent removals the second one finds nothing. A feature that
    # does not apply to the contract, or a value that it does not have (never set or already removed), is not found.
    # Returns the render before the removal when an event can be sent.
    def find_contract_entitlement_before!
      before = contract_entitlement
      result.not_found_failure!(resource: "feature").raise_if_error! unless before
      result.not_found_failure!(resource: "privilege").raise_if_error! if before.privileges.none? { it.code == privilege_code }

      render_contract_entitlement(before) if render_contract_entitlement_events?(contract)
    end

    # The plan still grants the feature, or the contract-only row is kept, so the feature still applies, unless a plan
    # entitlement or feature delete, which does not lock the contract, committed in between.
    def send_contract_entitlement_updated_events(before_render)
      result.entitlement = contract_entitlement
      result.not_found_failure!(resource: "feature").raise_if_error! unless result.entitlement

      if before_render
        send_contract_entitlement_events(contract, [[before_render, render_contract_entitlement(result.entitlement)]])
      end
    end

    def delete_contract_entitlement_value_if_exists
      entitlement = contract.entitlements.find_by(feature:)
      return unless entitlement
      entitlement.values.where(privilege:).update_all(discarded_columns) # rubocop:disable Rails/SkipsModelValidations

      discard_empty_contract_entitlement(entitlement) if contract_plan_entitlements(contract).where(feature:).exists?
    end

    # A contract stores a removal only when its plan sets the value.
    def add_privilege_removal_if_value_is_in_plan
      plan_entitlements = contract_plan_entitlements(contract).where(feature:)
      return unless EntitlementValue.where(entitlement: plan_entitlements, privilege:).exists?

      SubscriptionFeatureRemoval.insert_all( # rubocop:disable Rails/SkipsModelValidations
        [{organization_id: organization.id, contract_id: contract.id, entitlement_privilege_id: privilege.id}],
        unique_by: :idx_unique_privilege_removal_per_contract
      )
    end
  end
end
