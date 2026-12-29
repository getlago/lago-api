# frozen_string_literal: true

# Deleting a group checks this foreign key, which lost its index in 2025. Partial on `group_id IS NOT NULL`,
# as no aggregation sets the column any more; the check's `group_id = $1` implies it.
class AddCachedAggregationsGroupIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:cached_aggregations, nil, name: :index_cached_aggregations_on_group_id, valid: false)
      remove_index :cached_aggregations, name: :index_cached_aggregations_on_group_id, algorithm: :concurrently
    end

    add_index :cached_aggregations,
      :group_id,
      name: :index_cached_aggregations_on_group_id,
      where: "group_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :cached_aggregations, name: :index_cached_aggregations_on_group_id, algorithm: :concurrently, if_exists: true
  end
end
