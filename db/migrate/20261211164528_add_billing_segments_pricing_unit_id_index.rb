# frozen_string_literal: true

# Deleting a pricing unit checks this foreign key, and no index leads with `pricing_unit_id`.
# Partial on `pricing_unit_id IS NOT NULL`, which the check's `pricing_unit_id = $1` implies.
class AddBillingSegmentsPricingUnitIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:billing_segments, nil, name: :index_billing_segments_on_pricing_unit_id, valid: false)
      remove_index :billing_segments, name: :index_billing_segments_on_pricing_unit_id, algorithm: :concurrently
    end

    add_index :billing_segments,
      :pricing_unit_id,
      name: :index_billing_segments_on_pricing_unit_id,
      where: "pricing_unit_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :billing_segments, name: :index_billing_segments_on_pricing_unit_id, algorithm: :concurrently, if_exists: true
  end
end
