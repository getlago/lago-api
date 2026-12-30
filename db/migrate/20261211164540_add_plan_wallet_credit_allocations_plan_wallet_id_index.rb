# frozen_string_literal: true

# Deleting a plan wallet checks this foreign key, and the indexes that lead with `plan_wallet_id`
# only cover kept rows, which the check cannot use.
class AddPlanWalletCreditAllocationsPlanWalletIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:plan_wallet_credit_allocations, nil, name: :index_plan_wallet_credit_allocations_on_plan_wallet_id, valid: false)
      remove_index :plan_wallet_credit_allocations, name: :index_plan_wallet_credit_allocations_on_plan_wallet_id, algorithm: :concurrently
    end

    add_index :plan_wallet_credit_allocations, :plan_wallet_id, name: :index_plan_wallet_credit_allocations_on_plan_wallet_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :plan_wallet_credit_allocations, name: :index_plan_wallet_credit_allocations_on_plan_wallet_id, algorithm: :concurrently, if_exists: true
  end
end
