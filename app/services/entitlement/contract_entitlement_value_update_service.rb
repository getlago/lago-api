# frozen_string_literal: true

module Entitlement
  # Sets one privilege value of a contract (REST). A value is pinned: kept as a contract value even when it equals the
  # catalog plan value. A null value removes the plan value for the contract.
  class ContractEntitlementValueUpdateService < BaseService
    # entitlement: the feature as it applies to the contract after the write.
    Result = BaseResult[:entitlement]

    def initialize(contract:, feature_code:, privilege_code:, value:)
      @contract = contract
      @feature_code = feature_code
      @privilege_code = privilege_code
      @value = value
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      result.entitlement = value.nil? ? remove_plan_value : pin_value
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(value_error(e))
    end

    private

    attr_reader :contract, :feature_code, :privilege_code, :value
    delegate :organization, to: :contract

    def remove_plan_value
      ContractFeaturePrivilegeRemoveService.call!(contract:, feature_code:, privilege_code:, require_plan_value: true).entitlement
    end

    # The update checks that the feature applies under its own locks, and answers privilege not found from the
    # features it locks.
    def pin_value
      ContractEntitlementUpdateService.call!(
        contract:,
        entitlements_params: {feature_code => {privilege_code => value}},
        pinned: true,
        require_applied_features: true
      ).entitlements.find { it.code == feature_code }
    end

    # The body holds one value, so every field of the entitlements map (the entry path, the privilege value and the
    # feature limit) refers to it.
    def value_error(error)
      if error.is_a?(BaseService::ValidationFailure)
        error.remap(result) { (it.to_sym == :base) ? :base : :value }
      else
        error
      end
    end
  end
end
