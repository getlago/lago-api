# frozen_string_literal: true

module Entitlement
  # The entitlements of a catalog plan, newest first; a cursor replaces that order with its own.
  # The join drops the entitlements of a discarded feature, as v1 does.
  class PlanEntitlementsQuery < BaseQuery
    Result = BaseResult[:entitlements]
    Filters = BaseFilters[:catalog_plan_id]

    def call
      entitlements = Entitlement
        .where(organization:, catalog_plan_id: filters.catalog_plan_id)
        .joins(:feature)
        # The values are preloaded, not eager loaded: joined into the paged select, they would be read for the whole
        # organization. The feature stays eager loaded, as the join already reads it.
        .includes(:feature)
        .preload(values: :privilege)
        .newest_first

      result.entitlements = paginate(entitlements)
      result
    rescue BaseService::FailedResult
      result
    end
  end
end
