# frozen_string_literal: true

module Resolvers
  module Entitlement
    class ContractEntitlementsResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:view"

      description "Query the effective entitlements of a contract"

      argument :contract_id, ID, required: true

      type Types::Entitlement::ContractEntitlementObject.collection_type, null: false

      def resolve(contract_id:)
        contract = current_organization.contracts.find(contract_id)

        entitlements = ::Entitlement::SubscriptionEntitlement.for_contract(contract).to_a

        # One page holding the whole list, so the collection metadata answers.
        Kaminari.paginate_array(entitlements).page(1).per([entitlements.size, 1].max)
      rescue ActiveRecord::RecordNotFound
        not_found_error(resource: "contract")
      end
    end
  end
end
