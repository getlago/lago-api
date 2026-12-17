# frozen_string_literal: true

module Resolvers
  class ContractWalletConsumptionsResolver < Resolvers::BaseResolver
    include RequiresProductCatalog
    include RequiresCatalogWallets
    include AuthenticableApiUser
    include RequiredOrganization

    REQUIRED_PERMISSION = "contracts:view"

    description "Query the consumptions of a wallet of a contract: the credits its inbound entries paid to its outbound ones"

    argument :contract_wallet_id, ID, required: true, description: "Unique ID of the contract wallet"

    argument :invoice_id, ID, required: false, description: "Only the consumptions that paid this invoice"
    argument :wallet_transaction_id, ID, required: false,
      description: "Only the consumptions of this entry: what an inbound entry paid, or what funded an outbound one"

    argument :limit, Integer, required: false
    argument :page, Integer, required: false

    type Types::ContractWalletConsumptions::Object.collection_type, null: false

    def resolve(contract_wallet_id:, wallet_transaction_id: nil, invoice_id: nil, page: nil, limit: nil)
      wallet = ::CatalogWallet.where(organization: current_organization).find_by(id: contract_wallet_id)
      return not_found_error(resource: "contract_wallet") unless wallet

      result = ::ContractWalletConsumptionsQuery.call(
        organization: current_organization,
        pagination: {page:, limit:},
        filters: {contract_wallet_id: wallet.id, wallet_transaction_id:, invoice_id:}.compact
      )

      result.success? ? result.wallet_consumptions.reorder(::CursorPagination::DEFAULT_SORT) : result_error(result)
    end
  end
end
