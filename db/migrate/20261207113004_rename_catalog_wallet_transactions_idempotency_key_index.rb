# frozen_string_literal: true

class RenameCatalogWalletTransactionsIdempotencyKeyIndex < ActiveRecord::Migration[8.1]
  def change
    rename_index :catalog_wallet_transactions,
      :index_catalog_wallet_transactions_on_wallet_and_idempotency_key,
      :index_catalog_wallet_transactions_on_wallet_and_external_id
  end
end
