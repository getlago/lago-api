# frozen_string_literal: true

module UsageMonitoring
  class PlanWalletAlertsQuery < BaseQuery
    Result = BaseResult[:plan_wallet_alerts]
    Filters = BaseFilters[:plan_wallet_id]

    def call
      alerts = PlanWalletAlert.where(organization:, plan_wallet_id: filters.plan_wallet_id)
        .includes(:thresholds)
        .order(::CursorPagination::DEFAULT_SORT)

      result.plan_wallet_alerts = paginate(alerts)
      result
    end
  end
end
