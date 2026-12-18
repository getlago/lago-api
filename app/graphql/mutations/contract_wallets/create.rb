# frozen_string_literal: true

module Mutations
  module ContractWallets
    class Create < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "CreateContractWallet"
      description "Adds a wallet to a contract"

      input_object_class Types::ContractWallets::CreateInput
      type Types::ContractWallets::Object

      def resolve(contract_id:, **args)
        args[:scope] = args[:scope]&.map(&:to_h) if args.key?(:scope)

        result = ::ContractWallets::CreateService.call(
          contract: current_organization.contracts.find_by(id: contract_id),
          params: args
        )

        result.success? ? result.contract_wallet : result_error(result)
      end
    end
  end
end
