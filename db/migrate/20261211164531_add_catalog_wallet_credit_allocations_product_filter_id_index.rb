# frozen_string_literal: true

# Deleting a product filter checks this foreign key, and no index leads with `product_filter_id`.
# Partial on `product_filter_id IS NOT NULL`, which the check's `product_filter_id = $1` implies.
class AddCatalogWalletCreditAllocationsProductFilterIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:catalog_wallet_credit_allocations, nil, name: :index_catalog_wallet_credit_allocations_on_product_filter_id, valid: false)
      remove_index :catalog_wallet_credit_allocations, name: :index_catalog_wallet_credit_allocations_on_product_filter_id, algorithm: :concurrently
    end

    add_index :catalog_wallet_credit_allocations,
      :product_filter_id,
      name: :index_catalog_wallet_credit_allocations_on_product_filter_id,
      where: "product_filter_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :catalog_wallet_credit_allocations, name: :index_catalog_wallet_credit_allocations_on_product_filter_id, algorithm: :concurrently, if_exists: true
  end
end
