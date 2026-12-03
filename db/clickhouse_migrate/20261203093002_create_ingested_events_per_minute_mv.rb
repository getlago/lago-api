# frozen_string_literal: true

class CreateIngestedEventsPerMinuteMv < ActiveRecord::Migration[8.1]
  # Bucketed on the insert time, not the event timestamp: a backdated event counts in the minute
  # it arrived, so a minute stops changing once it has settled (see ingested_events_per_minute).
  def up
    safety_assured do
      execute <<~SQL
        CREATE MATERIALIZED VIEW IF NOT EXISTS ingested_events_per_minute_mv TO ingested_events_per_minute AS
        SELECT
          organization_id,
          toStartOfMinute(now()) AS minute,
          count() AS events
        FROM events_raw
        GROUP BY organization_id
      SQL
    end
  end

  def down
    safety_assured do
      execute "DROP VIEW IF EXISTS ingested_events_per_minute_mv"
    end
  end
end
