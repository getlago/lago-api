# frozen_string_literal: true

class CreateContractsTaxes < ActiveRecord::Migration[8.1]
  def change
    create_table :contracts_taxes, id: :uuid do |t|
      # The unique index below, led by contract_id, serves lookups by contract.
      t.references :contract, type: :uuid, null: false, foreign_key: true, index: false
      t.references :tax, type: :uuid, null: false, foreign_key: true
      t.references :organization, type: :uuid, null: false, foreign_key: true

      t.index %i[contract_id tax_id], unique: true
      t.timestamps
    end
  end
end
