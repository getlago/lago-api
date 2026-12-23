# frozen_string_literal: true

class AddSyncFromPlanToContracts < ActiveRecord::Migration[8.1]
  def change
    # Nullable: the previous version creates contracts without it, and Contract#sync_from_plan? reads
    # null as following the plan, when there is one.
    add_column :contracts, :sync_from_plan, :boolean, if_not_exists: true
  end
end
