# frozen_string_literal: true

# Deleting a catalog wallet checks this foreign key, and no index leads with `catalog_wallet_id`.
class AddUsageMonitoringCatalogWalletTriggeredAlertsCatalogWalletIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:usage_monitoring_catalog_wallet_triggered_alerts, nil, name: :idx_catalog_wallet_triggered_alerts_catalog_wallet_id, valid: false)
      remove_index :usage_monitoring_catalog_wallet_triggered_alerts, name: :idx_catalog_wallet_triggered_alerts_catalog_wallet_id, algorithm: :concurrently
    end

    add_index :usage_monitoring_catalog_wallet_triggered_alerts, :catalog_wallet_id, name: :idx_catalog_wallet_triggered_alerts_catalog_wallet_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :usage_monitoring_catalog_wallet_triggered_alerts, name: :idx_catalog_wallet_triggered_alerts_catalog_wallet_id, algorithm: :concurrently, if_exists: true
  end
end
