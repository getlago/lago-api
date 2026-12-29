# frozen_string_literal: true

module Resolvers
  class ContractWalletTransactionsResolver < Resolvers::BaseResolver
    include RequiresProductCatalog
    include RequiresCatalogWallets
    include AuthenticableApiUser
    include RequiredOrganization

    REQUIRED_PERMISSION = "contracts:view"

    description "Query the entries of a wallet of a contract"

    argument :contract_wallet_id, ID, required: true, description: "Unique ID of the contract wallet"

    argument :created_at_from, GraphQL::Types::ISO8601DateTime, required: false
    argument :created_at_to, GraphQL::Types::ISO8601DateTime, required: false
    argument :credit_allocation_code, String, required: false
    argument :direction, Types::ContractWalletTransactions::DirectionEnum, required: false
    argument :reason, Types::ContractWalletTransactions::ReasonEnum, required: false
    argument :status, Types::ContractWalletTransactions::StatusEnum, required: false

    argument :limit, Integer, required: false
    argument :page, Integer, required: false
    argument :search_term, String, required: false

    type Types::ContractWalletTransactions::Object.collection_type, null: false

    def resolve(contract_wallet_id:, page: nil, limit: nil, search_term: nil, **filters)
      wallet = ::CatalogWallet.where(organization: current_organization).find_by(id: contract_wallet_id)
      return not_found_error(resource: "contract_wallet") unless wallet

      result = ::ContractWalletTransactionsQuery.call(
        organization: current_organization,
        pagination: {page:, limit:},
        filters: {contract_wallet_id: wallet.id, **filters}.compact,
        search_term:
      )

      result.success? ? result.wallet_transactions : result_error(result)
    end
  end
end
