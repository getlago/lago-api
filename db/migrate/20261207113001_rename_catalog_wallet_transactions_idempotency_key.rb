# frozen_string_literal: true

class RenameCatalogWalletTransactionsIdempotencyKey < ActiveRecord::Migration[8.1]
  def change
    # Safe in a rolling deploy: no released code reads or writes the column.
    safety_assured { rename_column :catalog_wallet_transactions, :idempotency_key, :external_id }
  end
end
