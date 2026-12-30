# frozen_string_literal: true

# Deleting a catalog plan checks this foreign key, and the indexes that lead with `catalog_plan_id`
# only cover kept rows, which the check cannot use.
# Partial on `catalog_plan_id IS NOT NULL`, which the check's `catalog_plan_id = $1` implies.
class AddPlanRateCardsCatalogPlanIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:plan_rate_cards, nil, name: :index_plan_rate_cards_on_catalog_plan_id, valid: false)
      remove_index :plan_rate_cards, name: :index_plan_rate_cards_on_catalog_plan_id, algorithm: :concurrently
    end

    add_index :plan_rate_cards,
      :catalog_plan_id,
      name: :index_plan_rate_cards_on_catalog_plan_id,
      where: "catalog_plan_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :plan_rate_cards, name: :index_plan_rate_cards_on_catalog_plan_id, algorithm: :concurrently, if_exists: true
  end
end
