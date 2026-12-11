# frozen_string_literal: true

class AddJoinedAtToContractRateCards < ActiveRecord::Migration[8.1]
  def change
    add_column :contract_rate_cards, :joined_at, :datetime, if_not_exists: true
  end
end
