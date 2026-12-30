# frozen_string_literal: true

class PlanWalletsQuery < BaseQuery
  Result = BaseResult[:plan_wallets]
  Filters = BaseFilters[:plan_id, :created_at_from, :created_at_to]

  def call
    plan_wallets = PlanWallet.where(organization:).ransack(search_params).result
    plan_wallets = plan_wallets.where(catalog_plan_id: filters.plan_id) if filters.plan_id.present?
    plan_wallets = with_date_range(plan_wallets, :created_at)
    # Newest first, ties by id descending: the order REST pages them in, served by the cursor index.
    plan_wallets = plan_wallets.order(CursorPagination::DEFAULT_SORT)

    result.plan_wallets = paginate(plan_wallets)
    result
  rescue BaseService::FailedResult
    result
  end

  private

  def search_params
    return if search_term.blank?

    {m: "or", name_cont: search_term, code_cont: search_term}
  end
end
