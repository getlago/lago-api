# frozen_string_literal: true

# The lifetime usage refresh clock reads each organization's flagged rows in `ORDER BY id LIMIT`
# batches. With skewed statistics the planner walked the primary key over the whole table for
# organizations with many rows and few flagged ones: this index serves the batch directly.
class AddLifetimeUsagesFlaggedInvoicedByOrganizationIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:lifetime_usages, nil, name: :index_lifetime_usages_flagged_invoiced_by_organization, valid: false)
      remove_index :lifetime_usages, name: :index_lifetime_usages_flagged_invoiced_by_organization, algorithm: :concurrently
    end

    add_index :lifetime_usages,
      [:organization_id, :id],
      where: "deleted_at IS NULL AND recalculate_invoiced_usage = true",
      name: :index_lifetime_usages_flagged_invoiced_by_organization,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :lifetime_usages, name: :index_lifetime_usages_flagged_invoiced_by_organization, algorithm: :concurrently, if_exists: true
  end
end
