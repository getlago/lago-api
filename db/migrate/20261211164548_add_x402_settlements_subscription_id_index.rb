# frozen_string_literal: true

# Deleting a subscription checks this foreign key, and no index leads with `subscription_id`.
# Partial on `subscription_id IS NOT NULL`, which the check's `subscription_id = $1` implies.
class AddX402SettlementsSubscriptionIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:x402_settlements, nil, name: :index_x402_settlements_on_subscription_id, valid: false)
      remove_index :x402_settlements, name: :index_x402_settlements_on_subscription_id, algorithm: :concurrently
    end

    add_index :x402_settlements,
      :subscription_id,
      name: :index_x402_settlements_on_subscription_id,
      where: "subscription_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :x402_settlements, name: :index_x402_settlements_on_subscription_id, algorithm: :concurrently, if_exists: true
  end
end
