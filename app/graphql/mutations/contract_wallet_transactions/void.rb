# frozen_string_literal: true

module Mutations
  module ContractWalletTransactions
    class Void < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "VoidContractWalletTransaction"
      description "Voids credits of a settled inbound entry of a contract wallet"

      input_object_class Types::ContractWalletTransactions::VoidInput
      type Types::ContractWalletTransactions::Object

      def resolve(id:, **args)
        wallet_transaction = ::CatalogWalletTransaction
          .where(organization: current_organization, catalog_wallet_id: ::CatalogWallet.where(organization: current_organization).select(:id))
          .find_by(id:)

        if wallet_transaction
          # Without credit_amount, the service voids the whole remainder; an explicit null is refused.
          result = ::ContractWallets::VoidEntryService.call(
            contract_wallet: wallet_transaction.catalog_wallet,
            wallet_transaction:,
            params: args
          )

          result.success? ? result.wallet_transaction : result_error(result)
        else
          not_found_error(resource: "wallet_transaction")
        end
      end
    end
  end
end
