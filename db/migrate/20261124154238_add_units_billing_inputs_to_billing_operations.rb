# frozen_string_literal: true

class AddUnitsBillingInputsToBillingOperations < ActiveRecord::Migration[8.1]
  def change
    add_column :billing_operations, :units, :decimal, if_not_exists: true
  end
end
