# frozen_string_literal: true

class AddGeneratingContractInvoicesRecoveryIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = :index_invoices_on_generating_contract_recovery

  def up
    if index_exists?(:invoices, name: INDEX_NAME, valid: false)
      remove_index :invoices, name: INDEX_NAME, algorithm: :concurrently
    end

    # Generating invoices of type advance_charges or contract.
    add_index :invoices, [:created_at, :id],
      where: "status = 3 AND invoice_type IN (4, 6)",
      name: INDEX_NAME, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :invoices, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end
end
