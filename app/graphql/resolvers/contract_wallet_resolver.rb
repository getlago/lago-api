# frozen_string_literal: true

module Resolvers
  class ContractWalletResolver < Resolvers::BaseResolver
    include RequiresProductCatalog
    include RequiresCatalogWallets
    include AuthenticableApiUser
    include RequiredOrganization

    REQUIRED_PERMISSION = "contracts:view"

    description "Query a single wallet of a contract"

    argument :id, ID, required: true, description: "Unique ID of the contract wallet"

    type Types::ContractWallets::Object, null: true

    def resolve(id:)
      ::CatalogWallet.where(organization: current_organization).find_by(id:) || not_found_error(resource: "contract_wallet")
    end
  end
end
