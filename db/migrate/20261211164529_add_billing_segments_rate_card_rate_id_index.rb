# frozen_string_literal: true

# Deleting a rate card rate checks this foreign key, and no index leads with `rate_card_rate_id`.
# Partial on `rate_card_rate_id IS NOT NULL`, which the check's `rate_card_rate_id = $1` implies.
class AddBillingSegmentsRateCardRateIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:billing_segments, nil, name: :index_billing_segments_on_rate_card_rate_id, valid: false)
      remove_index :billing_segments, name: :index_billing_segments_on_rate_card_rate_id, algorithm: :concurrently
    end

    add_index :billing_segments,
      :rate_card_rate_id,
      name: :index_billing_segments_on_rate_card_rate_id,
      where: "rate_card_rate_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :billing_segments, name: :index_billing_segments_on_rate_card_rate_id, algorithm: :concurrently, if_exists: true
  end
end
