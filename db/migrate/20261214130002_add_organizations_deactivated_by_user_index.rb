# frozen_string_literal: true

# Serves the foreign key to users, so deleting a user does not scan organizations.
class AddOrganizationsDeactivatedByUserIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists` would then keep: drop it so that
    # a retry builds the index again.
    if index_exists?(:organizations, nil, name: :index_organizations_on_deactivated_by_user_id, valid: false)
      remove_index :organizations, name: :index_organizations_on_deactivated_by_user_id, algorithm: :concurrently
    end

    add_index :organizations, :deactivated_by_user_id, name: :index_organizations_on_deactivated_by_user_id,
      algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :organizations, name: :index_organizations_on_deactivated_by_user_id, algorithm: :concurrently,
      if_exists: true
  end
end
