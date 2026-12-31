# frozen_string_literal: true

class AddAddedToActiveContractAtToContractRateCards < ActiveRecord::Migration[8.1]
  def change
    add_column :contract_rate_cards, :added_to_active_contract_at, :datetime, if_not_exists: true
  end
end
