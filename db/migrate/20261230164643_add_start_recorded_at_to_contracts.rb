# frozen_string_literal: true

class AddStartRecordedAtToContracts < ActiveRecord::Migration[8.1]
  def change
    add_column :contracts, :start_recorded_at, :datetime, if_not_exists: true
  end
end
