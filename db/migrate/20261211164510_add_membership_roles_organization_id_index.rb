# frozen_string_literal: true

# The organization purge deletes membership roles by `organization_id`, and no index of
# `membership_roles` starts with that column.
class AddMembershipRolesOrganizationIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:membership_roles, nil, name: :index_membership_roles_on_organization_id, valid: false)
      remove_index :membership_roles, name: :index_membership_roles_on_organization_id, algorithm: :concurrently
    end

    add_index :membership_roles, :organization_id, name: :index_membership_roles_on_organization_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :membership_roles, name: :index_membership_roles_on_organization_id, algorithm: :concurrently, if_exists: true
  end
end
