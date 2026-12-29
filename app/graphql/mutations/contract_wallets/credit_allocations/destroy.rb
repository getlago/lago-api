# frozen_string_literal: true

module Mutations
  module ContractWallets
    module CreditAllocations
      class Destroy < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "contracts:update"

        graphql_name "DestroyContractWalletCreditAllocation"
        description "Deletes a credit allocation of a wallet of a contract"

        argument :id, ID, required: true

        type Types::CatalogWallets::CreditAllocations::Object

        def resolve(id:)
          result = ::CatalogWalletCreditAllocations::DestroyService.call(
            credit_allocation: ::CatalogWalletCreditAllocation.where(organization: current_organization).find_by(id:)
          )

          result.success? ? result.credit_allocation : result_error(result)
        end
      end
    end
  end
end
