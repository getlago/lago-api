# frozen_string_literal: true

class IndexContractRateCardTermsDueForReconciliation < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    if index_exists?(:contract_rate_cards_terms, nil, name: :index_due_units_terms, valid: false)
      remove_index :contract_rate_cards_terms, name: :index_due_units_terms, algorithm: :concurrently
    end
    add_index :contract_rate_cards_terms, :reconcile_at, name: :index_due_units_terms,
      where: "reconcile_at IS NOT NULL", algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :contract_rate_cards_terms, name: :index_due_units_terms, algorithm: :concurrently, if_exists: true
  end
end
