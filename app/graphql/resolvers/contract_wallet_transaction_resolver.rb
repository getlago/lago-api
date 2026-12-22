# frozen_string_literal: true

module Resolvers
  class ContractWalletTransactionResolver < Resolvers::BaseResolver
    include RequiresProductCatalog
    include RequiresCatalogWallets
    include AuthenticableApiUser
    include RequiredOrganization

    REQUIRED_PERMISSION = "contracts:view"

    description "Query a single entry of a wallet of a contract"

    argument :id, ID, required: true, description: "Unique ID of the contract wallet entry"

    type Types::ContractWalletTransactions::Object, null: true

    # Only the entries of a kept wallet, as REST reads them through their wallet.
    def resolve(id:)
      ::CatalogWalletTransaction
        .where(organization: current_organization, catalog_wallet_id: ::CatalogWallet.where(organization: current_organization).select(:id))
        .find_by(id:) || not_found_error(resource: "wallet_transaction")
    end
  end
end
