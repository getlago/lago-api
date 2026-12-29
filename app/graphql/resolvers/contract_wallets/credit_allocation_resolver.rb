# frozen_string_literal: true

module Resolvers
  module ContractWallets
    class CreditAllocationResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:view"

      description "Query a single credit allocation of a wallet of a contract"

      argument :id, ID, required: true, description: "Unique ID of the credit allocation"

      type Types::CatalogWallets::CreditAllocations::Object, null: true

      def resolve(id:)
        ::CatalogWalletCreditAllocation.where(organization: current_organization).find_by(id:) || not_found_error(resource: "credit_allocation")
      end
    end
  end
end
