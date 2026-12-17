# frozen_string_literal: true

# Deleting a contract checks this foreign key, and the indexes that lead with `contract_id`
# only cover kept rows, which the check cannot use.
class AddCatalogWalletsContractIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:catalog_wallets, nil, name: :index_catalog_wallets_on_contract_id, valid: false)
      remove_index :catalog_wallets, name: :index_catalog_wallets_on_contract_id, algorithm: :concurrently
    end

    add_index :catalog_wallets, :contract_id, name: :index_catalog_wallets_on_contract_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :catalog_wallets, name: :index_catalog_wallets_on_contract_id, algorithm: :concurrently, if_exists: true
  end
end
