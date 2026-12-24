# frozen_string_literal: true

# A failed automatic top-up retried by hand can be pending next to another one. Lago still starts one at a time:
# CatalogWallets::ThresholdTopUp::CreateService checks for a pending one under the contract and wallet locks.
class MakeCatalogWalletTransactionsPendingOngoingBalanceIndexNonUnique < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  UNIQUE_INDEX = :index_catalog_wallet_transactions_one_pending_ongoing_balance
  INDEX = :index_catalog_wallet_transactions_on_pending_ongoing_balance
  PENDING_ONGOING_BALANCE = "allocation_type = 'ongoing_balance' AND status = 'pending'"

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:catalog_wallet_transactions, nil, name: INDEX, valid: false)
      remove_index :catalog_wallet_transactions, name: INDEX, algorithm: :concurrently
    end

    add_index :catalog_wallet_transactions, :catalog_wallet_id,
      where: PENDING_ONGOING_BALANCE,
      name: INDEX,
      algorithm: :concurrently,
      if_not_exists: true

    remove_index :catalog_wallet_transactions, name: UNIQUE_INDEX, algorithm: :concurrently, if_exists: true
  end

  # Fails while a wallet has two pending automatic top-ups.
  def down
    if index_exists?(:catalog_wallet_transactions, nil, name: UNIQUE_INDEX, valid: false)
      remove_index :catalog_wallet_transactions, name: UNIQUE_INDEX, algorithm: :concurrently
    end

    add_index :catalog_wallet_transactions, :catalog_wallet_id,
      unique: true,
      where: PENDING_ONGOING_BALANCE,
      name: UNIQUE_INDEX,
      algorithm: :concurrently,
      if_not_exists: true

    remove_index :catalog_wallet_transactions, name: INDEX, algorithm: :concurrently, if_exists: true
  end
end
