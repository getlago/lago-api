# frozen_string_literal: true

module Resolvers
  class ContractWalletsResolver < Resolvers::BaseResolver
    include RequiresProductCatalog
    include RequiresCatalogWallets
    include AuthenticableApiUser
    include RequiredOrganization

    REQUIRED_PERMISSION = "contracts:view"

    description "Query the wallets of a contract"

    argument :contract_id, ID, required: true, description: "Unique ID of the contract"

    argument :limit, Integer, required: false
    argument :page, Integer, required: false
    argument :search_term, String, required: false

    type Types::ContractWallets::Object.collection_type, null: false

    def resolve(contract_id:, page: nil, limit: nil, search_term: nil)
      contract = current_organization.contracts.find_by(id: contract_id)

      if contract
        ::ContractWalletsQuery.call(
          organization: current_organization,
          filters: {contract_id: contract.id},
          pagination: {page:, limit:},
          search_term:
        ).contract_wallets.preload(::V2::WalletScope::SELECTORS_PRELOAD)
      else
        not_found_error(resource: "contract")
      end
    end
  end
end
