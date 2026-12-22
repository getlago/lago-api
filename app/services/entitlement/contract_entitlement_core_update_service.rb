# frozen_string_literal: true

module Entitlement
  # Merges the overrides of one feature into a contract, or with `partial: false` replaces them: a privilege left out of
  # the params goes back to the plan value, or is dropped when the plan does not set it, and a null value removes the
  # plan value with the rows that ContractFeaturePrivilegeRemoveService writes (value_is_mandatory when the plan does
  # not set it).
  # A value equal to the plan value is stored as a contract value, so it no longer follows a plan change.
  class ContractEntitlementCoreUpdateService < BaseService
    include ::Entitlement::Concerns::CreateOrUpdateConcern
    include ::Entitlement::Concerns::OverrideOwnerConcern
    include ::Entitlement::Concerns::EntryPathConcern
    include ::Entitlement::Concerns::OverrideWritesConcern
    include ::Entitlement::Concerns::FeatureRemovalsConcern

    Result = BaseResult[:failed_field]

    # With `path:`, the path of the entry in the request (entitlements.<feature>), the failures of a privilege are
    # on entitlements.<feature>.<privilege>.
    def initialize(contract:, feature:, plan_entitlement:, sub_entitlement:, privilege_params:, path: nil, partial: true)
      @contract = contract
      @feature = feature
      @plan_entitlement = plan_entitlement
      @sub_entitlement = sub_entitlement
      @sent_privilege_params = privilege_params.to_h.with_indifferent_access
      @path = path
      @partial = partial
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

    attr_reader :contract, :feature, :plan_entitlement, :sub_entitlement, :sent_privilege_params, :path, :partial
    delegate :organization, to: :contract
    alias_method :partial?, :partial

    def owner_key
      :contract
    end

    def override_owner
      contract
    end

    # The values to write. With `partial: false`, a null value of a privilege that the plan sets is a removal, not a
    # write; any other null reaches the write, which refuses it with value_is_mandatory.
    def privilege_params
      @privilege_params ||= if partial?
        sent_privilege_params
      else
        sent_privilege_params.reject { |code, value| value.nil? && plan_sets_value_of?(code) }
      end
    end

    # An unknown code finds no plan value, and the write then answers not found.
    def plan_sets_value_of?(code)
      contract_plan_sets_value?(contract, feature, feature.privileges.find { it.code == code })
    end

    def process_single_entitlement
      delete_feature_entitlement_removals

      if plan_entitlement.nil? && sub_entitlement.nil?
        create_entitlement_and_values_for_owner
      else
        sub_entitlement = self.sub_entitlement || create_entitlement_for_owner
        unless partial?
          reset_missing_contract_values(plan_entitlement, sub_entitlement)
          remove_null_plan_values(sub_entitlement)
        end
        update_values_for_owner(plan_entitlement, sub_entitlement, keep_plan_values: true, keep_stored_values: true)
        discard_empty_contract_entitlement(sub_entitlement) if plan_entitlement
      end
    end

    # A privilege left out loses its contract value and removal, as ContractEntitlementValueResetService drops them,
    # so a plan value applies again. The candidates come from the kept values read under the caller's locks. A
    # contract-only feature keeps its row, even without values.
    def reset_missing_contract_values(plan_entitlement, sub_entitlement)
      values = plan_entitlement&.values.to_a + sub_entitlement.values.to_a
      privileges = values.map(&:privilege).reject { sent_privilege_params.key?(it.code) }.uniq(&:id)

      privileges.each do |privilege|
        discard_contract_privilege_value(sub_entitlement, privilege)
        discard_contract_privilege_removal(contract, privilege)
      end
    end

    # The unique index makes the removal of a privilege already removed a no-op.
    def remove_null_plan_values(sub_entitlement)
      (sent_privilege_params.keys - privilege_params.keys).each do |code|
        privilege = find_privilege!(code)
        discard_contract_privilege_value(sub_entitlement, privilege)
        add_contract_privilege_removal_if_value_is_in_plan(contract, feature, privilege)
      end
    end

    # Every privilege of the entry is checked before a value is compared with the plan value: an unknown privilege
    # or a value of the wrong type fails on the path of the privilege.
    def validate_privilege_params!
      sent_privilege_params.each do |privilege_code, value|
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
