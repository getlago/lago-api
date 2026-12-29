# frozen_string_literal: true

module UsageMonitoring
  class CatalogWalletAlertsQuery < BaseQuery
    Result = BaseResult[:catalog_wallet_alerts]
    Filters = BaseFilters[:catalog_wallet_id]

    def call
      alerts = CatalogWalletAlert.where(organization:, catalog_wallet_id: filters.catalog_wallet_id)
        .includes(:thresholds)
        .order(::CursorPagination::DEFAULT_SORT)

      result.catalog_wallet_alerts = paginate(alerts)
      result
    end
  end
end
