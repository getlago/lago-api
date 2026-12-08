# frozen_string_literal: true

class SetCachedAggregationsAutovacuumAnalyzeThreshold < ActiveRecord::Migration[8.1]
  def up
    # No index leads with timestamp, so the planner cannot correct estimates past a stale histogram,
    # and the global scale factor puts the trigger months out on a table this size.
    safety_assured do
      execute <<~SQL
        ALTER TABLE cached_aggregations SET (
          autovacuum_analyze_scale_factor = 0,
          autovacuum_analyze_threshold = 50000
        );
      SQL
    end
  end

  def down
    safety_assured do
      execute <<~SQL
        ALTER TABLE cached_aggregations RESET (
          autovacuum_analyze_scale_factor,
          autovacuum_analyze_threshold
        );
      SQL
    end
  end
end
