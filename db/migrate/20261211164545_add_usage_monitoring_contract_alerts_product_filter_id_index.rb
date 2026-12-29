# frozen_string_literal: true

# Deleting a product filter checks this foreign key, and no index leads with `product_filter_id`.
# Partial on `product_filter_id IS NOT NULL`, which the check's `product_filter_id = $1` implies.
class AddUsageMonitoringContractAlertsProductFilterIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:usage_monitoring_contract_alerts, nil, name: :index_usage_monitoring_contract_alerts_on_product_filter_id, valid: false)
      remove_index :usage_monitoring_contract_alerts, name: :index_usage_monitoring_contract_alerts_on_product_filter_id, algorithm: :concurrently
    end

    add_index :usage_monitoring_contract_alerts,
      :product_filter_id,
      name: :index_usage_monitoring_contract_alerts_on_product_filter_id,
      where: "product_filter_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :usage_monitoring_contract_alerts, name: :index_usage_monitoring_contract_alerts_on_product_filter_id, algorithm: :concurrently, if_exists: true
  end
end
