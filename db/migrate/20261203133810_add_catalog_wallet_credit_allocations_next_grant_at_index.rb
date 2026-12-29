# frozen_string_literal: true

class AddCatalogWalletCreditAllocationsNextGrantAtIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:catalog_wallet_credit_allocations, nil, name: :index_catalog_wallet_credit_allocations_on_next_grant_at, valid: false)
      remove_index :catalog_wallet_credit_allocations, name: :index_catalog_wallet_credit_allocations_on_next_grant_at, algorithm: :concurrently
    end

    add_index :catalog_wallet_credit_allocations,
      :next_grant_at,
      where: "deleted_at IS NULL",
      name: :index_catalog_wallet_credit_allocations_on_next_grant_at,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :catalog_wallet_credit_allocations, name: :index_catalog_wallet_credit_allocations_on_next_grant_at, algorithm: :concurrently, if_exists: true
  end
end
