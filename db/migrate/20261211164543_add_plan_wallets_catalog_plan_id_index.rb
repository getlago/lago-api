# frozen_string_literal: true

# Deleting a catalog plan checks this foreign key, and the indexes that lead with `catalog_plan_id`
# only cover kept rows, which the check cannot use.
class AddPlanWalletsCatalogPlanIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:plan_wallets, nil, name: :index_plan_wallets_on_catalog_plan_id, valid: false)
      remove_index :plan_wallets, name: :index_plan_wallets_on_catalog_plan_id, algorithm: :concurrently
    end

    add_index :plan_wallets, :catalog_plan_id, name: :index_plan_wallets_on_catalog_plan_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :plan_wallets, name: :index_plan_wallets_on_catalog_plan_id, algorithm: :concurrently, if_exists: true
  end
end
