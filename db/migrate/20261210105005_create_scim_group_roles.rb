# frozen_string_literal: true

class CreateScimGroupRoles < ActiveRecord::Migration[8.1]
  def change
    create_table :scim_group_roles, id: :uuid do |t|
      t.references :organization, type: :uuid, null: false, foreign_key: true
      t.references :scim_group, type: :uuid, null: false, index: false
      t.references :role, type: :uuid, null: false, foreign_key: true
      t.datetime :deleted_at
      t.timestamps

      t.index %i[scim_group_id role_id],
        unique: true,
        where: "deleted_at IS NULL",
        name: "index_scim_group_roles_uniqueness"

      t.foreign_key :scim_groups,
        column: %i[scim_group_id organization_id],
        primary_key: %i[id organization_id],
        name: "scim_group_roles_scim_group_fk"
    end
  end
end
