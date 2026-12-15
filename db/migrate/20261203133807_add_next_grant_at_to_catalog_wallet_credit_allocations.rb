# frozen_string_literal: true

class AddNextGrantAtToCatalogWalletCreditAllocations < ActiveRecord::Migration[8.1]
  def change
    add_column :catalog_wallet_credit_allocations, :next_grant_at, :datetime, if_not_exists: true
  end
end
