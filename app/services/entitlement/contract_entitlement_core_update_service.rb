# frozen_string_literal: true

module Entitlement
  # Merges the overrides of one feature into a contract.
  class ContractEntitlementCoreUpdateService < BaseService
    include ::Entitlement::Concerns::CreateOrUpdateConcern
    include ::Entitlement::Concerns::OverrideOwnerConcern
    include ::Entitlement::Concerns::EntryPathConcern
    include ::Entitlement::Concerns::OverrideWritesConcern

    Result = BaseResult[:failed_field]

    # With `path:`, the path of the entry in the request (entitlements.<feature>), the failures of a privilege are
    # on entitlements.<feature>.<privilege>.
    def initialize(contract:, feature:, plan_entitlement:, sub_entitlement:, privilege_params:, path: nil)
      @contract = contract
      @feature = feature
      @plan_entitlement = plan_entitlement
      @sub_entitlement = sub_entitlement
      @privilege_params = privilege_params.to_h.with_indifferent_access
      @path = path
      super
    end

    # It takes no lock and sends nothing: the caller locks the contract before it reads plan_entitlement and
    # sub_entitlement, then logs and sends the events.
    def call
      return result.not_found_failure!(resource: "feature") unless feature

      validate_privilege_params! if path

      ActiveRecord::Base.transaction do
        process_single_entitlement
      end

      result
    end

    private

    attr_reader :contract, :feature, :plan_entitlement, :sub_entitlement, :privilege_params, :path
    delegate :organization, to: :contract

    def owner_key
      :contract
    end

    def override_owner
      contract
    end

    def process_single_entitlement
      if plan_entitlement.nil? && sub_entitlement.nil?
        delete_feature_entitlement_removals
        create_entitlement_and_values_for_owner
      elsif plan_entitlement && privilege_params_same_as_plan?(plan_entitlement) && !contract_overrides_outside_params?
        restore_plan_default(sub_entitlement)
      else
        delete_feature_entitlement_removals

        sub_entitlement = self.sub_entitlement || create_entitlement_for_owner
        update_values_for_owner(plan_entitlement, sub_entitlement)
        discard_empty_contract_entitlement(sub_entitlement) if plan_entitlement
      end
    end

    # A merge keeps the overrides of the privileges that the body does not name, so the plan default is only
    # restored as a whole when the contract row has none.
    def contract_overrides_outside_params?
      if sub_entitlement
        sub_entitlement.values.any? { !privilege_params.key?(it.privilege.code) }
      else
        false
      end
    end

    # Every privilege of the entry is checked before a value is compared with the plan value: an unknown privilege
    # or a value of the wrong type fails on the path of the privilege.
    def validate_privilege_params!
      privilege_params.each do |privilege_code, value|
        privilege_path = :"#{path}.#{privilege_code}"
        privilege = feature.privileges.find { it.code == privilege_code } || not_found_at!(privilege_path, "privilege")

        validate_value(value, privilege, path: privilege_path)
      end
    end

    # Without a path, the caller gets the ActiveRecord::RecordInvalid of an invalid value.
    def save_value!(privilege, &)
      path ? save_value_at!(:"#{path}.#{privilege.code}", &) : yield
    end
  end
end
