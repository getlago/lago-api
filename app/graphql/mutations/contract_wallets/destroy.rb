# frozen_string_literal: true

module Mutations
  module ContractWallets
    class Destroy < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "DestroyContractWallet"
      description "Deletes a wallet of a contract that holds no credit and has no credit allocations, with its alerts"

      argument :id, ID, required: true

      type Types::ContractWallets::Object

      def resolve(id:)
        result = ::ContractWallets::DestroyService.call(
          contract_wallet: ::CatalogWallet.where(organization: current_organization).find_by(id:)
        )

        result.success? ? result.contract_wallet : result_error(result)
      end
    end
  end
end
