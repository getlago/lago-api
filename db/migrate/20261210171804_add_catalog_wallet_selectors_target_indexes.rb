# frozen_string_literal: true

class AddCatalogWalletSelectorsTargetIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TARGET_COLUMNS = %i[selector_type fee_type product_id product_filter_id].freeze

  def up
    add_target_index(:index_catalog_wallet_selectors_on_plan_wallet_and_target, :plan_wallet_id)
    add_target_index(:index_catalog_wallet_selectors_on_catalog_wallet_and_target, :catalog_wallet_id)
  end

  def down
    remove_index :catalog_wallet_selectors,
      name: :index_catalog_wallet_selectors_on_catalog_wallet_and_target,
      algorithm: :concurrently,
      if_exists: true
    remove_index :catalog_wallet_selectors,
      name: :index_catalog_wallet_selectors_on_plan_wallet_and_target,
      algorithm: :concurrently,
      if_exists: true
  end

  private

  def add_target_index(name, owner_column)
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists` would then keep:
    # drop it so that a retry builds the index again.
    if index_exists?(:catalog_wallet_selectors, nil, name:, valid: false)
      remove_index :catalog_wallet_selectors, name:, algorithm: :concurrently
    end

    add_index :catalog_wallet_selectors, [owner_column, *TARGET_COLUMNS],
      unique: true,
      nulls_not_distinct: true,
      where: "#{owner_column} IS NOT NULL",
      name:,
      algorithm: :concurrently,
      if_not_exists: true
  end
end
