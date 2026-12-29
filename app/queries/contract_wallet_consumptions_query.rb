# frozen_string_literal: true

class ContractWalletConsumptionsQuery < BaseQuery
  Result = BaseResult[:wallet_consumptions]
  Filters = BaseFilters[:contract_wallet_id, :wallet_transaction_id, :invoice_id, :created_at_from, :created_at_to]

  def call
    validate_filters
    return result if result.error.present?

    consumptions = CatalogWalletConsumption.where(organization:)
    consumptions = with_contract_wallet(consumptions) if filters.contract_wallet_id.present?
    consumptions = with_wallet_transaction(consumptions) if filters.wallet_transaction_id.present?
    consumptions = with_invoice(consumptions) if filters.invoice_id.present?
    consumptions = with_date_range(consumptions, :created_at)
    # Newest first, ties by id descending: the order REST pages them in.
    consumptions = consumptions.order(CursorPagination::DEFAULT_SORT)

    result.wallet_consumptions = paginate(consumptions)
    result
  rescue BaseService::FailedResult
    result
  end

  private

  def filters_contract
    @filters_contract ||= Queries::ContractWalletConsumptionsQueryFiltersContract.new
  end

  # A consumption has no wallet of its own: it belongs to the wallet of the entry that paid.
  def with_contract_wallet(scope)
    scope.where(inbound_transaction_id: CatalogWalletTransaction.where(catalog_wallet_id: filters.contract_wallet_id).select(:id))
  end

  # Either side of the row, as v1 lists both an entry's consumptions and a debit's fundings.
  def with_wallet_transaction(scope)
    scope.where(inbound_transaction_id: filters.wallet_transaction_id)
      .or(scope.where(outbound_transaction_id: filters.wallet_transaction_id))
  end

  def with_invoice(scope)
    scope.where(outbound_transaction_id: CatalogWalletTransaction.where(organization:, invoice_id: filters.invoice_id).select(:id))
  end
end
