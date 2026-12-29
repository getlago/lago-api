# frozen_string_literal: true

class AddTaxRateToIntegrationItems < ActiveRecord::Migration[8.1]
  def change
    add_column :integration_items, :tax_rate, :decimal, if_not_exists: true
  end
end
