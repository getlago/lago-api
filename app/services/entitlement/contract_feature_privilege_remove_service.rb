# frozen_string_literal: true

module Entitlement
  # Removes a privilege value from a contract. A contract logs contract_entitlement.updated only.
  class ContractFeaturePrivilegeRemoveService < BaseService
    include Concerns::OwnerLockConcern
    include Concerns::OverrideOwnerConcern
    include Concerns::ContractEntitlementEventsConcern
    include Concerns::FeatureRemovalsConcern
    include Concerns::ContractPrivilegeConcern

    # entitlement: the feature as it applies to the contract after the removal.
    Result = BaseResult[:feature_code, :privilege_code, :entitlement]

    # require_plan_value: refuses with value_is_mandatory a privilege that the plan sets no value for. The 404s come
    # first, in the same order either way: the feature, then the privilege.
    def initialize(contract:, feature_code:, privilege_code:, require_plan_value: false)
      @contract = contract
      @feature_code = feature_code
      @privilege_code = privilege_code
      @require_plan_value = require_plan_value
      super
    end

    def call
      # The feature and privilege are looked up under the lock, so a contract that cannot be edited refuses any code.
      return result.not_found_failure!(resource: "contract") unless contract

      ActiveRecord::Base.transaction do
        lock_contract!(contract)
        lock_feature_for_removal!(feature)
        before_render = find_contract_entitlement_before!
        discard_contract_privilege_value_keeping_contract_only_row
        add_contract_privilege_removal_if_value_is_in_plan(contract, feature, privilege)
        send_contract_entitlement_updated_events(before_render)
      end

      result.feature_code = feature_code
      result.privilege_code = privilege_code
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :contract, :feature_code, :privilege_code, :require_plan_value

    # Read under the contract lock, so that of two concurrent removals the second one finds nothing. A feature that
    # does not apply to the contract, then a privilege unknown on it, or a value that it does not have (never set or
    # already removed), is not found. Returns the render before the removal when an event can be sent.
    def find_contract_entitlement_before!
      before = contract_entitlement
      result.not_found_failure!(resource: "feature").raise_if_error! unless before
      find_privilege!
      find_plan_value! if require_plan_value
      result.not_found_failure!(resource: "privilege").raise_if_error! if before.privileges.none? { it.code == privilege_code }

      render_contract_entitlement(before) if render_contract_entitlement_events?(contract)
    end

    # Runs before the already removed check, which then still answers privilege not found for a plan value. A contract
    # value of a privilege that the plan does not set is kept.
    def find_plan_value!
      unless contract_plan_sets_value?(contract, feature, privilege)
        result.single_validation_failure!(field: :value, error_code: "value_is_mandatory").raise_if_error!
      end
    end
  end
end
