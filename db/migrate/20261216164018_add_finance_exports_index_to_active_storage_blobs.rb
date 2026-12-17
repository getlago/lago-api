# frozen_string_literal: true

# Serves the daily cleanup of finance assistant exports, which own no record: without it, each run would scan every blob.
class AddFinanceExportsIndexToActiveStorageBlobs < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists` would then keep.
    if index_exists?(:active_storage_blobs, nil, name: :index_active_storage_blobs_on_finance_exports, valid: false)
      remove_index :active_storage_blobs, name: :index_active_storage_blobs_on_finance_exports, algorithm: :concurrently
    end

    add_index :active_storage_blobs,
      :created_at,
      where: "filename LIKE '%_finance_export.csv'",
      name: :index_active_storage_blobs_on_finance_exports,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :active_storage_blobs, name: :index_active_storage_blobs_on_finance_exports, algorithm: :concurrently, if_exists: true
  end
end
