# frozen_string_literal: true

class AddBillingTimezoneToContractRateCards < ActiveRecord::Migration[8.1]
  def change
    add_column :contract_rate_cards, :billing_timezone, :string, if_not_exists: true
  end
end
