# frozen_string_literal: true

class AddPricingInputsToBillingOperationSegments < ActiveRecord::Migration[8.1]
  def change
    add_column :billing_operation_segments, :units, :decimal, if_not_exists: true
    add_column :billing_operation_segments, :prepaid_units, :decimal, if_not_exists: true
    add_column :billing_operation_segments, :units_intervals, :jsonb, if_not_exists: true
  end
end
