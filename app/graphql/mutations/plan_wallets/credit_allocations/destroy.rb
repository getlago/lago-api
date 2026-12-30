# frozen_string_literal: true

module Mutations
  module PlanWallets
    module CreditAllocations
      class Destroy < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "plans:update"

        graphql_name "DestroyPlanWalletCreditAllocation"
        description "Deletes a credit allocation of a wallet template of a catalog plan"

        argument :id, ID, required: true

        type Types::CatalogWallets::CreditAllocations::Object

        def resolve(id:)
          result = ::CatalogWalletCreditAllocations::DestroyService.call(
            credit_allocation: ::PlanWalletCreditAllocation.where(organization: current_organization).find_by(id:)
          )

          result.success? ? result.credit_allocation : result_error(result)
        end
      end
    end
  end
end
