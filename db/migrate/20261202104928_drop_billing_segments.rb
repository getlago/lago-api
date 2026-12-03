# frozen_string_literal: true

class DropBillingSegments < ActiveRecord::Migration[8.1]
  def up
    safety_assured do
      drop_table :billing_segments, if_exists: true
      drop_enum :billing_segment_status, if_exists: true
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Dropped billing segment rows cannot be restored"
  end
end
