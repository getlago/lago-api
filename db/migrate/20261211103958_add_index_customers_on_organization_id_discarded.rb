# frozen_string_literal: true

# Counting the tax links of an organization's discarded customers reads only those customers:
# `index_customers_on_organization_id_kept` leaves them out and `index_customers_on_deleted_at`
# reads the discarded customers of every organization.
class AddIndexCustomersOnOrganizationIdDiscarded < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:customers, nil, name: :index_customers_on_organization_id_discarded, valid: false)
      remove_index :customers, name: :index_customers_on_organization_id_discarded, algorithm: :concurrently
    end

    add_index :customers,
      :organization_id,
      where: "deleted_at IS NOT NULL",
      name: :index_customers_on_organization_id_discarded,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :customers, name: :index_customers_on_organization_id_discarded, algorithm: :concurrently, if_exists: true
  end
end
