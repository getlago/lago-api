# frozen_string_literal: true

class AddAwaitingWalletRefreshToContracts < ActiveRecord::Migration[8.1]
  def change
    add_column :contracts, :awaiting_wallet_refresh, :boolean, default: false, null: false, if_not_exists: true
  end
end
