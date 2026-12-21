# frozen_string_literal: true

class AddContractsAwaitingWalletRefreshIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:contracts, nil, name: :index_contracts_on_awaiting_wallet_refresh, valid: false)
      remove_index :contracts, name: :index_contracts_on_awaiting_wallet_refresh, algorithm: :concurrently
    end

    # On id: the clocks' find_each filters on the flag and walks by id, and only a few rows are flagged at a time.
    add_index :contracts,
      :id,
      where: "awaiting_wallet_refresh = true",
      name: :index_contracts_on_awaiting_wallet_refresh,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :contracts, name: :index_contracts_on_awaiting_wallet_refresh, algorithm: :concurrently, if_exists: true
  end
end
