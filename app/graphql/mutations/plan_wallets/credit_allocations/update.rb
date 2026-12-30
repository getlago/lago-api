# frozen_string_literal: true

module Mutations
  module PlanWallets
    module CreditAllocations
      class Update < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "plans:update"

        graphql_name "UpdatePlanWalletCreditAllocation"
        description "Updates a credit allocation of a wallet template of a catalog plan"

        input_object_class Types::CatalogWallets::CreditAllocations::UpdateInput
        type Types::CatalogWallets::CreditAllocations::Object

        def resolve(id:, **args)
          result = ::CatalogWalletCreditAllocations::UpdateService.call(
            credit_allocation: ::PlanWalletCreditAllocation.where(organization: current_organization).find_by(id:),
            params: args
          )

          result.success? ? result.credit_allocation : result_error(result)
        end
      end
    end
  end
end
