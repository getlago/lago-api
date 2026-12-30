# frozen_string_literal: true

class CatalogWalletCreditAllocationsQuery < BaseQuery
  Result = BaseResult[:credit_allocations]
  Filters = BaseFilters[:catalog_wallet_id]

  def call
    credit_allocations = CatalogWalletCreditAllocation.where(organization:, catalog_wallet_id: filters.catalog_wallet_id)
      .ransack(search_params).result
      # Selects the grant counts with the rows, so they take no query per row.
      .with_granted_billing_cycles
      .preload(:product, product_filter: :product)
      # Newest first, ties by id descending: the order REST lists them in.
      .order(::CursorPagination::DEFAULT_SORT)

    result.credit_allocations = paginate(credit_allocations)
    result
  end

  private

  def search_params
    return if search_term.blank?

    {code_cont: search_term}
  end
end
