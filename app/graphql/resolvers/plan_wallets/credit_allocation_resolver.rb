# frozen_string_literal: true

module Resolvers
  module PlanWallets
    class CreditAllocationResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:view"

      description "Query a single credit allocation of a wallet template of a catalog plan"

      argument :id, ID, required: true, description: "Unique ID of the credit allocation"

      type Types::CatalogWallets::CreditAllocations::Object, null: true

      def resolve(id:)
        ::PlanWalletCreditAllocation.where(organization: current_organization).find_by(id:) || not_found_error(resource: "credit_allocation")
      end
    end
  end
end
