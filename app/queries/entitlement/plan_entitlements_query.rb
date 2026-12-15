# frozen_string_literal: true

module Entitlement
  # The entitlements of a catalog plan. The join drops the entitlements of a discarded feature, as v1 does.
  class PlanEntitlementsQuery < BaseQuery
    Result = BaseResult[:entitlements]
    Filters = BaseFilters[:catalog_plan_id, :created_at_from, :created_at_to]

    def call
      entitlements = Entitlement
        .where(organization:, catalog_plan_id: filters.catalog_plan_id)
        .joins(:feature)
        .includes(:catalog_plan, :feature, values: :privilege)
      entitlements = with_date_range(entitlements, :created_at)

      result.entitlements = paginate(entitlements)
      result
    rescue BaseService::FailedResult
      result
    end
  end
end
