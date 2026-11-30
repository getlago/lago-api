# frozen_string_literal: true

module Resolvers
  module Entitlement
    class ContractEntitlementResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:view"

      description "Retrieve the effective entitlement of a feature on a contract"

      argument :contract_id, ID, required: true
      argument :feature_code, String, required: true

      type Types::Entitlement::ContractEntitlementObject, null: false

      def resolve(contract_id:, feature_code:)
        contract = current_organization.contracts.find(contract_id)

        # The effective list already leaves out unknown features and those removed on the contract.
        entitlement = ::Entitlement::SubscriptionEntitlement.for_contract(contract).find { it.code == feature_code }

        # Resource feature, as REST v2 answers on contract entitlements.
        entitlement || not_found_error(resource: "feature")
      rescue ActiveRecord::RecordNotFound
        not_found_error(resource: "contract")
      end
    end
  end
end
