# frozen_string_literal: true

class AddCoverageNotNullCheckConstraintsToBillingOperations < ActiveRecord::Migration[8.1]
  def change
    add_check_constraint :billing_operations,
      "coverage_started_at IS NOT NULL",
      name: "billing_operations_coverage_started_at_null",
      validate: false,
      if_not_exists: true

    add_check_constraint :billing_operations,
      "coverage_ended_at IS NOT NULL",
      name: "billing_operations_coverage_ended_at_null",
      validate: false,
      if_not_exists: true
  end
end
