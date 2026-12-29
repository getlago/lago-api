# frozen_string_literal: true

module Mutations
  module ContractWallets
    class Update < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "UpdateContractWallet"
      description "Updates a wallet of a contract"

      input_object_class Types::ContractWallets::UpdateInput
      type Types::ContractWallets::Object

      def resolve(id:, **args)
        args[:scope] = args[:scope]&.map(&:to_h) if args.key?(:scope)

        result = ::ContractWallets::UpdateService.call(
          contract_wallet: ::CatalogWallet.where(organization: current_organization).find_by(id:),
          params: args
        )

        result.success? ? result.contract_wallet : result_error(result)
      end
    end
  end
end
