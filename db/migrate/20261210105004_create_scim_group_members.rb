# frozen_string_literal: true

class CreateScimGroupMembers < ActiveRecord::Migration[8.1]
  def change
    create_table :scim_group_members, id: :uuid do |t|
      t.references :organization, type: :uuid, null: false, foreign_key: true
      t.references :scim_group, type: :uuid, null: false, index: false
      t.references :membership, type: :uuid, null: false
      t.datetime :deleted_at
      t.timestamps

      t.index %i[scim_group_id membership_id],
        unique: true,
        where: "deleted_at IS NULL",
        name: "index_scim_group_members_uniqueness"

      t.foreign_key :scim_groups,
        column: %i[scim_group_id organization_id],
        primary_key: %i[id organization_id],
        name: "scim_group_members_scim_group_fk"
      t.foreign_key :memberships,
        column: %i[membership_id organization_id],
        primary_key: %i[id organization_id],
        name: "scim_group_members_membership_fk"
    end
  end
end
