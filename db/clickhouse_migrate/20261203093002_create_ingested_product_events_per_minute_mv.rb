# frozen_string_literal: true

class CreateIngestedProductEventsPerMinuteMv < ActiveRecord::Migration[8.1]
  # Only product_events_raw is counted. Every event of a product catalog organization goes there
  # when the product topic is configured, through the v1 and v2 APIs alike, so the product topic
  # is a precondition of this count. Bucketed on the insert time, not the event timestamp: a
  # backdated event counts in the minute it arrived, so a minute stops changing once it has
  # settled (see ingested_events_per_minute).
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
