# frozen_string_literal: true

class DropBillingSegments < ActiveRecord::Migration[8.1]
  def up
    safety_assured do
      # Dropping the foreign keys also locks busy tables such as invoices, even when billing_segments is empty.
      execute <<~SQL
        SELECT set_config('lock_timeout', '1s', true)
        FROM pg_settings
        WHERE name = 'lock_timeout' AND setting::integer NOT BETWEEN 1 AND 1000
      SQL

      drop_table :billing_segments, if_exists: true
      drop_enum :billing_segment_status, if_exists: true
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Dropped billing segment rows cannot be restored"
  end
end
