# frozen_string_literal: true

class ContractWalletsQuery < BaseQuery
  Result = BaseResult[:contract_wallets]
  Filters = BaseFilters[:contract_id, :created_at_from, :created_at_to]

  def call
    contract_wallets = CatalogWallet.where(organization:).ransack(search_params).result
    contract_wallets = contract_wallets.where(contract_id: filters.contract_id) if filters.contract_id.present?
    contract_wallets = with_date_range(contract_wallets, :created_at)
    # Newest first, ties by id descending: the order REST pages them in, served by the cursor index.
    contract_wallets = contract_wallets.order(CursorPagination::DEFAULT_SORT)

    result.contract_wallets = paginate(contract_wallets)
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
