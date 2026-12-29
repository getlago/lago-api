# frozen_string_literal: true

class CreateScimGroups < ActiveRecord::Migration[8.1]
  def change
    create_table :scim_groups, id: :uuid do |t|
      t.references :organization, type: :uuid, null: false, foreign_key: true
      t.string :display_name, null: false
      t.datetime :deleted_at
      t.timestamps

      t.index %i[id organization_id], unique: true, name: "index_scim_groups_by_id_and_organization"
    end
  end
end
