# frozen_string_literal: true

class CreateIngestedEventsPerMinute < ActiveRecord::Migration[8.0]
  # The events each organization sent, per minute of their insert into ClickHouse. A minute is
  # final once it has passed, so a reader can process each closed minute once.
  def up
    safety_assured do
      execute <<~SQL
        CREATE TABLE IF NOT EXISTS ingested_events_per_minute (
          organization_id String,
          minute DateTime,
          events UInt64
        ) ENGINE = SummingMergeTree
        ORDER BY (minute, organization_id)
        TTL minute + INTERVAL 30 DAY
      SQL
    end
  end

  def down
    safety_assured do
      execute "DROP TABLE IF EXISTS ingested_events_per_minute"
    end
  end
end
