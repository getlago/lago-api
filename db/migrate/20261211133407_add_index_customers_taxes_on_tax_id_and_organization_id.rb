# frozen_string_literal: true

# Counting the customer links of a page of taxes filters on `tax_id` and `organization_id`:
# with both in one index the count runs as an index-only scan, without reading each link row.
class AddIndexCustomersTaxesOnTaxIdAndOrganizationId < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:customers_taxes, nil, name: :index_customers_taxes_on_tax_id_and_organization_id, valid: false)
      remove_index :customers_taxes, name: :index_customers_taxes_on_tax_id_and_organization_id, algorithm: :concurrently
    end

    add_index :customers_taxes,
      [:tax_id, :organization_id],
      name: :index_customers_taxes_on_tax_id_and_organization_id,
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :customers_taxes, name: :index_customers_taxes_on_tax_id_and_organization_id, algorithm: :concurrently, if_exists: true
  end
end
