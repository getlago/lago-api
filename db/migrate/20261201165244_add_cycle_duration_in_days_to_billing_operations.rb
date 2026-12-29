# frozen_string_literal: true

class AddCycleDurationInDaysToBillingOperations < ActiveRecord::Migration[8.1]
  def change
    add_column :billing_operations, :cycle_duration_in_days, :integer, if_not_exists: true
  end
end
