# frozen_string_literal: true

class CreateIngestedEventsPerMinute < ActiveRecord::Migration[8.1]
  # The events each product catalog organization sent, per minute of their insert into
  # ClickHouse, fed by ingested_product_events_per_minute_mv on product_events_raw. A minute is
  # stamped when the insert starts but only readable once its part is committed, and on a
  # replicated or shared table once the reading replica has it, so it can still grow a short
  # while after it ends. Readers leave it to settle, on ClickHouse's clock:
  # minute < toStartOfMinute(now() - INTERVAL 2 MINUTE).
  #
  # Daily partitions, so the TTL drops whole parts instead of rewriting them.
  def up
    safety_assured do
      execute <<~SQL
        CREATE TABLE IF NOT EXISTS ingested_events_per_minute (
          organization_id String,
          minute DateTime,
          events UInt64
        ) ENGINE = SummingMergeTree
        PARTITION BY toYYYYMMDD(minute)
        ORDER BY (minute, organization_id)
        TTL minute + INTERVAL 30 DAY
        SETTINGS ttl_only_drop_parts = 1
      SQL
    end
  end

  def down
    safety_assured do
      execute "DROP VIEW IF EXISTS ingested_product_events_per_minute_mv"
      execute "DROP TABLE IF EXISTS ingested_events_per_minute"
    end
  end
end
