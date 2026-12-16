# frozen_string_literal: true

module Entitlement
  module Concerns
    # The steps shared by the services that drop a contract's value of one privilege (removal and reset), so both
    # routes keep the same result. The includer defines `contract`, `feature_code` and `privilege_code`, and includes
    # OverrideOwnerConcern, ContractEntitlementEventsConcern and FeatureRemovalsConcern.
    module ContractPrivilegeConcern
      extend ActiveSupport::Concern

      private

      def feature
        @feature ||= contract.organization.features.find_by(code: feature_code)
      end

      def privilege
        @privilege ||= contract.organization.privileges.find_by(code: privilege_code, feature:)
      end

      def contract_entitlement
        SubscriptionEntitlement.for_contract_feature(contract, feature)
      end

      # A privilege delete holds the feature lock, so the privilege read before it may be discarded since.
      def find_privilege!
        result.not_found_failure!(resource: "privilege").raise_if_error! if privilege.nil? || privilege.reload.discarded?
      end

      # The empty row is discarded only when the plan grants the feature, so the row of a feature that only the
      # contract grants is kept. Returns the number of values discarded.
      def discard_contract_privilege_value_keeping_contract_only_row
        entitlement = contract.entitlements.find_by(feature:)
        return 0 unless entitlement

        count = discard_contract_privilege_value(entitlement, privilege)
        discard_empty_contract_entitlement(entitlement) if contract_plan_entitlements(contract).where(feature:).exists?
        count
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
    end
  end
end
