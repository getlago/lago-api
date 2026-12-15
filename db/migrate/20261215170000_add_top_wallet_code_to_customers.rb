# frozen_string_literal: true

class AddTopWalletCodeToCustomers < ActiveRecord::Migration[8.1]
  def change
    add_column :customers, :top_wallet_code, :string, if_not_exists: true
  end
end
