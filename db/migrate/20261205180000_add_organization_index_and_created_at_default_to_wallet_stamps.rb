# frozen_string_literal: true

class AddOrganizationIndexAndCreatedAtDefaultToWalletStamps < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # The database clock orders rows written by different pods, which an application clock cannot.
    change_column_default :wallet_stamps, :created_at, from: nil, to: -> { "clock_timestamp()" }

    if index_exists?(:wallet_stamps, :organization_id, name: :index_wallet_stamps_on_organization_id, valid: false)
      remove_index :wallet_stamps, name: :index_wallet_stamps_on_organization_id, algorithm: :concurrently
    end

    add_index :wallet_stamps, :organization_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :wallet_stamps, :organization_id, algorithm: :concurrently, if_exists: true
    change_column_default :wallet_stamps, :created_at, from: -> { "clock_timestamp()" }, to: nil
  end
end
