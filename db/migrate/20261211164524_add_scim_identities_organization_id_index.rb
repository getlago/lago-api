# frozen_string_literal: true

# The organization purge deletes SCIM identities by `organization_id`, and the indexes that start
# with it only cover kept identities, so the discarded ones would be scanned.
class AddScimIdentitiesOrganizationIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:scim_identities, nil, name: :index_scim_identities_on_organization_id, valid: false)
      remove_index :scim_identities, name: :index_scim_identities_on_organization_id, algorithm: :concurrently
    end

    add_index :scim_identities, :organization_id, name: :index_scim_identities_on_organization_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :scim_identities, name: :index_scim_identities_on_organization_id, algorithm: :concurrently, if_exists: true
  end
end
