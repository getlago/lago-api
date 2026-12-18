# frozen_string_literal: true

class AddRealtimeUsageDatesToOrganizations < ActiveRecord::Migration[8.1]
  class Organization < ApplicationRecord
    self.table_name = "organizations"
  end

  def change
    add_column :organizations, :realtime_usage_ingestion_started_at, :datetime, if_not_exists: true
    add_column :organizations, :realtime_usage_serving_starts_at, :datetime, if_not_exists: true

    reversible { |direction| direction.up { backfill_dates } }
  end

  # When the ingestion of these organizations really started is not recorded, so only the windows
  # opened from now on are known to be complete.
  def backfill_dates
    Organization.reset_column_information

    now = Time.current
    organizations = Organization
      .where("'realtime_usage' = ANY(feature_flags)")
      .where(realtime_usage_ingestion_started_at: nil)
    # Internal dates, which no client sees.
    # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt
    organizations.update_all(realtime_usage_ingestion_started_at: now, realtime_usage_serving_starts_at: now)
    # rubocop:enable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt
  end
end
