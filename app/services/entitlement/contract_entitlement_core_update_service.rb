# frozen_string_literal: true

module Entitlement
  # Merges the overrides of one feature into a contract, or with `partial: false` replaces them: a privilege left out of
  # the params no longer applies to the contract, with the rows that ContractFeaturePrivilegeRemoveService writes.
  # With `pinned: true`, a value equal to the plan value is stored as a contract value instead of restoring the plan
  # default, so it no longer follows a plan change.
  class ContractEntitlementCoreUpdateService < BaseService
    include ::Entitlement::Concerns::CreateOrUpdateConcern
    include ::Entitlement::Concerns::OverrideOwnerConcern
    include ::Entitlement::Concerns::EntryPathConcern
    include ::Entitlement::Concerns::OverrideWritesConcern
    include ::Entitlement::Concerns::FeatureRemovalsConcern

    Result = BaseResult[:failed_field]

    # With `path:`, the path of the entry in the request (entitlements.<feature>), the failures of a privilege are
    # on entitlements.<feature>.<privilege>.
    def initialize(contract:, feature:, plan_entitlement:, sub_entitlement:, privilege_params:, path: nil, partial: true, pinned: false)
      @contract = contract
      @feature = feature
      @plan_entitlement = plan_entitlement
      @sub_entitlement = sub_entitlement
      @privilege_params = privilege_params.to_h.with_indifferent_access
      @path = path
      @partial = partial
      @pinned = pinned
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

    attr_reader :contract, :feature, :plan_entitlement, :sub_entitlement, :privilege_params, :path, :partial, :pinned
    delegate :organization, to: :contract
    alias_method :partial?, :partial
    alias_method :pinned?, :pinned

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
      # A full input replaces the overrides outside the params, so it restores the plan default even with some.
      # A stored contract value that the params send again stays, so a pinned value survives an unchanged save.
      elsif !pinned? && plan_entitlement && privilege_params_same_as_plan?(plan_entitlement) &&
          !stored_contract_values_sent? && (!partial? || !contract_overrides_outside_params?)
        restore_plan_default(sub_entitlement)
      else
        delete_feature_entitlement_removals

        sub_entitlement = self.sub_entitlement || create_entitlement_for_owner
        remove_missing_contract_values(plan_entitlement, sub_entitlement) unless partial?
        update_values_for_owner(plan_entitlement, sub_entitlement, keep_plan_values: pinned?, keep_stored_values: true)
        discard_empty_contract_entitlement(sub_entitlement) if plan_entitlement
      end
    end

    # The candidates come from the kept values read under the caller's locks, so a privilege discarded before the call
    # gets no removal. A contract-only feature keeps its row, even without values.
    def remove_missing_contract_values(plan_entitlement, sub_entitlement)
      values = plan_entitlement&.values.to_a + sub_entitlement.values.to_a
      privileges = values.map(&:privilege).reject { privilege_params.key?(it.code) }.uniq(&:id)

      privileges.each do |privilege|
        discard_contract_privilege_value(sub_entitlement, privilege)
        add_contract_privilege_removal_if_value_is_in_plan(contract, feature, privilege)
      end
    end

    def stored_contract_values_sent?
      return false unless sub_entitlement

      sub_entitlement.values.any? do |value|
        code = value.privilege.code
        privilege_params.key?(code) && value_is_the_same?(value.privilege.value_type, privilege_params[code], value.value)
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

    # Without a path, the caller gets the ActiveRecord::RecordInvalid of an invalid value. GraphQL clients read every
    # value failure on <privilege>_privilege_value, as validate_value names it.
    def save_value!(privilege, &)
      if path
        save_value_at!(:"#{path}.#{privilege.code}", value_field: :"#{privilege.code}_privilege_value", &)
      else
        yield
      end
    end
  end
end
