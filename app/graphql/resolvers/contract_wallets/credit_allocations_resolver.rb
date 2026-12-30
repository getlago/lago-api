# frozen_string_literal: true

module Resolvers
  module ContractWallets
    class CreditAllocationsResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:view"

      description "Query the credit allocations of a wallet of a contract"

      argument :contract_wallet_id, ID, required: true, description: "Unique ID of the contract wallet"

      argument :limit, Integer, required: false
      argument :page, Integer, required: false
      argument :search_term, String, required: false

      type Types::CatalogWallets::CreditAllocations::Object.collection_type, null: false

      def resolve(contract_wallet_id:, page: nil, limit: nil, search_term: nil)
        contract_wallet = ::CatalogWallet.where(organization: current_organization).find_by(id: contract_wallet_id)

        if contract_wallet
          ::CatalogWalletCreditAllocationsQuery.call(
            organization: current_organization,
            filters: {catalog_wallet_id: contract_wallet.id},
            pagination: {page:, limit:},
            search_term:
          ).credit_allocations
        else
          not_found_error(resource: "contract_wallet")
        end
      end
    end
  end
end
