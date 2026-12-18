# frozen_string_literal: true

module Mutations
  module ContractWalletTransactions
    class TopUp < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "TopUpContractWallet"
      description "Adds credits to a contract wallet, free or invoiced through a credit purchase"

      input_object_class Types::ContractWalletTransactions::TopUpInput
      type Types::ContractWalletTransactions::Object

      def resolve(contract_wallet_id:, **args)
        contract_wallet = ::CatalogWallet.where(organization: current_organization).find_by(id: contract_wallet_id)

        if contract_wallet
          # Unsent arguments stay absent and an explicit null stays nil, so the service answers as REST does.
          result = ::ContractWallets::TopUpService.call(contract_wallet:, params: args)

          result.success? ? result.wallet_transaction : result_error(result)
        else
          not_found_error(resource: "contract_wallet")
        end
      end
    end
  end
end
