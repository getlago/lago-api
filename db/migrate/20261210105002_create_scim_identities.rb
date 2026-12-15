# frozen_string_literal: true

class CreateScimIdentities < ActiveRecord::Migration[8.1]
  def change
    create_enum :scim_identity_resource_type, %w[user group]

    create_table :scim_identities, id: :uuid do |t|
      t.references :organization, type: :uuid, null: false, foreign_key: true, index: false
      t.enum :resource_type, enum_type: :scim_identity_resource_type, null: false
      t.uuid :resource_id, null: false
      t.string :external_id
      t.string :scim_user_name
      t.jsonb :raw_payload, null: false, default: {}
      t.datetime :deleted_at
      t.timestamps

      t.index %i[organization_id resource_type external_id],
        unique: true,
        where: "deleted_at IS NULL",
        name: "index_scim_identities_on_external_id"
      t.index %i[organization_id resource_type resource_id],
        unique: true,
        where: "deleted_at IS NULL",
        name: "index_scim_identities_on_resource_id"
      # SCIM userName is unique per service provider, compared case-insensitively.
      t.index "organization_id, resource_type, lower(scim_user_name)",
        unique: true,
        where: "deleted_at IS NULL AND scim_user_name IS NOT NULL",
        name: "index_scim_identities_on_scim_user_name"
    end
  end
end
