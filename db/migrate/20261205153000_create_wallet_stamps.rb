# frozen_string_literal: true

class CreateWalletStamps < ActiveRecord::Migration[8.1]
  def change
    create_table :wallet_stamps, id: :uuid do |t|
      t.references :organization, type: :uuid, null: false, foreign_key: true, index: false
      t.references :customer, type: :uuid, null: false, foreign_key: true, index: false
      t.string :wallet_code
      t.datetime :effective_from, null: false
      t.datetime :created_at, null: false, default: -> { "clock_timestamp()" }

      t.index :organization_id
      t.index %i[customer_id effective_from created_at id],
        order: {effective_from: :desc, created_at: :desc, id: :desc},
        name: :idx_wallet_stamps_customer_effective_from
    end
  end
end
