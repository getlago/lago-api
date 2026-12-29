# frozen_string_literal: true

class PlanWalletCreditAllocationsQuery < BaseQuery
  Result = BaseResult[:credit_allocations]
  Filters = BaseFilters[:plan_wallet_id]

  def call
    credit_allocations = PlanWalletCreditAllocation.where(organization:, plan_wallet_id: filters.plan_wallet_id)
      .ransack(search_params).result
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
