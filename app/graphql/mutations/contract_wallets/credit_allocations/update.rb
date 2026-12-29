# frozen_string_literal: true

module Mutations
  module ContractWallets
    module CreditAllocations
      class Update < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "contracts:update"

        graphql_name "UpdateContractWalletCreditAllocation"
        description "Updates a credit allocation of a wallet of a contract"

        input_object_class Types::CatalogWallets::CreditAllocations::UpdateInput
        type Types::CatalogWallets::CreditAllocations::Object

        def resolve(id:, **args)
          result = ::CatalogWalletCreditAllocations::UpdateService.call(
            credit_allocation: ::CatalogWalletCreditAllocation.where(organization: current_organization).find_by(id:),
            params: args
          )

          result.success? ? result.credit_allocation : result_error(result)
        end
      end
    end
  end
end
