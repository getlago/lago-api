# frozen_string_literal: true

class AddCurrencyToContracts < ActiveRecord::Migration[8.1]
  def change
    # Nullable: the previous version creates contracts without it, and Contract#currency falls back.
    add_column :contracts, :currency, :string, if_not_exists: true
  end
end
