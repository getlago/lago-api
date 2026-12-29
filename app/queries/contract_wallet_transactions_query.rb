# frozen_string_literal: true

class ContractWalletTransactionsQuery < BaseQuery
  Result = BaseResult[:wallet_transactions]
  Filters = BaseFilters[:contract_wallet_id, :direction, :status, :reason, :credit_allocation_code, :created_at_from, :created_at_to]

  def call
    validate_filters
    return result if result.error.present?

    wallet_transactions = CatalogWalletTransaction.where(organization:)
    wallet_transactions = wallet_transactions.where(catalog_wallet_id: filters.contract_wallet_id) if filters.contract_wallet_id.present?
    wallet_transactions = wallet_transactions.where(direction: filters.direction) if filters.direction.present?
    wallet_transactions = wallet_transactions.where(status: filters.status) if filters.status.present?
    wallet_transactions = wallet_transactions.where(reason: filters.reason) if filters.reason.present?
    wallet_transactions = with_credit_allocation_code(wallet_transactions) if filters.credit_allocation_code.present?
    wallet_transactions = with_date_range(wallet_transactions, :created_at)
    wallet_transactions = with_search_term(wallet_transactions) if search_term.present?
    # Newest first, ties by id descending: the order REST pages them in, served by the cursor index.
    wallet_transactions = wallet_transactions.order(CursorPagination::DEFAULT_SORT)

    result.wallet_transactions = paginate(wallet_transactions)
    result
  rescue BaseService::FailedResult
    result
  end

  private

  def filters_contract
    @filters_contract ||= Queries::ContractWalletTransactionsQueryFiltersContract.new
  end

  # Removed ones too: a wallet keeps the transactions of a credit allocation after its removal, and its code
  # can then be given to another one.
  def with_credit_allocation_code(scope)
    credit_allocations = CatalogWalletCreditAllocation.with_discarded.where(organization:, code: filters.credit_allocation_code)

    scope.where(credit_allocation_id: credit_allocations.select(:id))
  end

  def with_search_term(scope)
    escaped_term = "%#{CatalogWalletTransaction.sanitize_sql_like(search_term)}%"
    credit_allocations = CatalogWalletCreditAllocation.with_discarded.where(organization:)
      .where("catalog_wallet_credit_allocations.code ILIKE ?", escaped_term)
    credit_allocations = credit_allocations.where(catalog_wallet_id: filters.contract_wallet_id) if filters.contract_wallet_id.present?

    matches = scope.where("catalog_wallet_transactions.external_id ILIKE ?", escaped_term)
      .or(scope.where(credit_allocation_id: credit_allocations.select(:id)))
    matches = matches.or(scope.where(id: search_term)) if search_term.match?(UUID_REGEX)
    matches
  end
end
