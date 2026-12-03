# frozen_string_literal: true

class CreateIngestedProductEventsPerMinuteMv < ActiveRecord::Migration[8.1]
  # Each event goes to one of the two raw tables, so it is counted once, by one of the two views:
  # v1 events of a product catalog organization go to product_events_raw when the product topic
  # is configured and to events_raw otherwise; v2 events always go to the product topic. Without
  # that topic, v2 events of a PostgreSQL-store organization reach neither table and are not
  # counted, so the product topic is a precondition of this count.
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
