# frozen_string_literal: true

class CreateIngestedProductEventsPerMinuteMv < ActiveRecord::Migration[8.0]
  # Product catalog organizations send to product_events_raw when its topic is configured, and to
  # events_raw otherwise, so each event is counted once, by one of the two views.
  def up
    return unless table_exists?(:product_events_raw)

    safety_assured do
      execute <<~SQL
        CREATE MATERIALIZED VIEW IF NOT EXISTS ingested_product_events_per_minute_mv TO ingested_events_per_minute AS
        SELECT
          organization_id,
          toStartOfMinute(now()) AS minute,
          count() AS events
        FROM product_events_raw
        GROUP BY organization_id
      SQL
    end
  end

  def down
    safety_assured do
      execute "DROP VIEW IF EXISTS ingested_product_events_per_minute_mv"
    end
  end
end
