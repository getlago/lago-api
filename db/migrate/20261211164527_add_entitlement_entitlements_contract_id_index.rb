# frozen_string_literal: true

# Deleting a contract checks this foreign key, and the only index with `contract_id` covers kept entitlements.
# Partial on `contract_id IS NOT NULL`, as only contract entitlements set it; the check's `contract_id = $1` implies it.
class AddEntitlementEntitlementsContractIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:entitlement_entitlements, nil, name: :index_entitlement_entitlements_on_contract_id, valid: false)
      remove_index :entitlement_entitlements, name: :index_entitlement_entitlements_on_contract_id, algorithm: :concurrently
    end

    add_index :entitlement_entitlements,
      :contract_id,
      name: :index_entitlement_entitlements_on_contract_id,
      where: "contract_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :entitlement_entitlements, name: :index_entitlement_entitlements_on_contract_id, algorithm: :concurrently, if_exists: true
  end
end
