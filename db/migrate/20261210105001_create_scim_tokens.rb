# frozen_string_literal: true

class CreateScimTokens < ActiveRecord::Migration[8.1]
  def change
    create_table :scim_tokens, id: :uuid do |t|
      t.references :organization, type: :uuid, null: false, foreign_key: true
      t.string :name, null: false
      t.string :token_digest, null: false
      t.datetime :last_used_at
      t.datetime :expires_at
      t.datetime :deleted_at
      t.timestamps

      t.index :token_digest, where: "deleted_at IS NULL"
    end
  end
end
