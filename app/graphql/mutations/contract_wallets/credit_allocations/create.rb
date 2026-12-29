# frozen_string_literal: true

module Mutations
  module ContractWallets
    module CreditAllocations
      class Create < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "contracts:update"

        graphql_name "CreateContractWalletCreditAllocation"
        description "Adds a credit allocation to a wallet of a contract"

        input_object_class Types::CatalogWallets::CreditAllocations::CreateInput
        argument :contract_wallet_id, ID, required: true

        type Types::CatalogWallets::CreditAllocations::Object

        def resolve(contract_wallet_id:, **args)
          contract_wallet = ::CatalogWallet.where(organization: current_organization).find_by(id: contract_wallet_id)

          # The service would answer on `wallet`; REST answers on `contract_wallet`.
          if contract_wallet
            result = ::CatalogWalletCreditAllocations::CreateService.call(catalog_wallet: contract_wallet, params: args)

            result.success? ? result.credit_allocation : result_error(result)
          else
            not_found_error(resource: "contract_wallet")
          end
        end
      end
    end
  end
end
