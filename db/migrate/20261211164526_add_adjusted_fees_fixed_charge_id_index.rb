# frozen_string_literal: true

# Deleting a fixed charge checks this foreign key, which has no index. Partial on
# `fixed_charge_id IS NOT NULL`, as few adjusted fees set it; the check's `fixed_charge_id = $1` implies it.
class AddAdjustedFeesFixedChargeIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:adjusted_fees, nil, name: :index_adjusted_fees_on_fixed_charge_id, valid: false)
      remove_index :adjusted_fees, name: :index_adjusted_fees_on_fixed_charge_id, algorithm: :concurrently
    end

    add_index :adjusted_fees,
      :fixed_charge_id,
      name: :index_adjusted_fees_on_fixed_charge_id,
      where: "fixed_charge_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :adjusted_fees, name: :index_adjusted_fees_on_fixed_charge_id, algorithm: :concurrently, if_exists: true
  end
end
