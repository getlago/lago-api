# frozen_string_literal: true

module Entitlement
  # Drops the contract's own value or removal of one privilege (REST), so the plan value applies again. A contract
  # logs contract_entitlement.updated only.
  class ContractEntitlementValueResetService < BaseService
    include Concerns::OwnerLockConcern
    include Concerns::OverrideOwnerConcern
    include Concerns::ContractEntitlementEventsConcern
    include Concerns::FeatureRemovalsConcern
    include Concerns::ContractPrivilegeConcern

    # entitlement: the feature as it applies to the contract after the reset.
    Result = BaseResult[:entitlement]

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
        lock_feature_for_removal!(feature)
        before_render = find_contract_entitlement_before!
        discard_own_value_or_removal!
        send_contract_entitlement_updated_events(before_render)
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :contract, :feature_code, :privilege_code

    # Read under the contract lock, so that of two concurrent resets the second one finds nothing to drop. The
    # privilege is not looked up in the entitlement: a privilege removed for the contract is hidden from it.
    # Returns the render before the reset when an event can be sent.
    def find_contract_entitlement_before!
      before = contract_entitlement
      result.not_found_failure!(resource: "feature").raise_if_error! unless before
      find_privilege!

      render_contract_entitlement(before) if render_contract_entitlement_events?(contract)
    end

    # A pinned value equal to the plan value is a row too, so it counts as the contract's own value. A 404 rolls
    # back the discards.
    def discard_own_value_or_removal!
      value_count = discard_contract_privilege_value_keeping_contract_only_row
      removal_count = discard_contract_privilege_removal(contract, privilege)

      if value_count.zero? && removal_count.zero?
        result.not_found_failure!(resource: "entitlement_value").raise_if_error!
      end
    end
  end
end
