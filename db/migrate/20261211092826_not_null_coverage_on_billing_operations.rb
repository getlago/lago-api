# frozen_string_literal: true

class NotNullCoverageOnBillingOperations < ActiveRecord::Migration[8.1]
  COLUMNS = {
    coverage_started_at: "billing_operations_coverage_started_at_null",
    coverage_ended_at: "billing_operations_coverage_ended_at_null"
  }.freeze

  def up
    # Finish both validation scans before taking a lock that blocks writes.
    COLUMNS.each_value { |constraint| validate_check_constraint :billing_operations, name: constraint }
    COLUMNS.each_key { |column| change_column_null :billing_operations, column, false }
    COLUMNS.each_value { |constraint| remove_check_constraint :billing_operations, name: constraint }
  end

  def down
    COLUMNS.each do |column, constraint|
      add_check_constraint :billing_operations, "#{column} IS NOT NULL", name: constraint, validate: false, if_not_exists: true
      change_column_null :billing_operations, column, true
    end
  end
end
