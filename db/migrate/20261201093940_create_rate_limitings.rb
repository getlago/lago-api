# frozen_string_literal: true

class CreateRateLimitings < ActiveRecord::Migration[8.1]
  def change
    create_enum :rate_limiting_tag, %w[self_serve_sandbox self_serve_production]

    create_table :rate_limitings, id: :uuid do |t|
      t.references :organization, type: :uuid, foreign_key: true, null: false, index: {unique: true}
      t.enum :tag, enum_type: "rate_limiting_tag", null: false
      t.jsonb :limits, null: false, default: {}
      t.timestamps
    end
  end
end
