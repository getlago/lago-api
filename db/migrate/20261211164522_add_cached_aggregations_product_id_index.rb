# frozen_string_literal: true

# Deleting a product checks this foreign key, and the only index with `product_id` leads with
# `contract_id`. Partial on `product_id IS NOT NULL`, as only contract usage sets the column, so
# subscription aggregations never enter the index; the check's `product_id = $1` implies the predicate.
class AddCachedAggregationsProductIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:cached_aggregations, nil, name: :index_cached_aggregations_on_product_id, valid: false)
      remove_index :cached_aggregations, name: :index_cached_aggregations_on_product_id, algorithm: :concurrently
    end

    add_index :cached_aggregations,
      :product_id,
      name: :index_cached_aggregations_on_product_id,
      where: "product_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :cached_aggregations, name: :index_cached_aggregations_on_product_id, algorithm: :concurrently, if_exists: true
  end
end
