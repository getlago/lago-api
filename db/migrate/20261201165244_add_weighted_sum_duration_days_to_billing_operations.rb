# frozen_string_literal: true

class AddWeightedSumDurationDaysToBillingOperations < ActiveRecord::Migration[8.1]
  def change
    add_column :billing_operations, :weighted_sum_duration_days, :integer, if_not_exists: true
  end
end
