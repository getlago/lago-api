# frozen_string_literal: true

# The `(organization_id, code)` index only covers kept connections, so the organization purge,
# which also deletes discarded ones, and the foreign key check on `organizations` scan the table.
class AddX402ConnectionsOrganizationIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:x402_connections, nil, name: :index_x402_connections_on_organization_id, valid: false)
      remove_index :x402_connections, name: :index_x402_connections_on_organization_id, algorithm: :concurrently
    end

    add_index :x402_connections, :organization_id, name: :index_x402_connections_on_organization_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :x402_connections, name: :index_x402_connections_on_organization_id, algorithm: :concurrently, if_exists: true
  end
end
