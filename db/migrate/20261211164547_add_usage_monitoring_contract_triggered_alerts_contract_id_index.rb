# frozen_string_literal: true

# Deleting a contract checks this foreign key, and no index leads with `contract_id`.
class AddUsageMonitoringContractTriggeredAlertsContractIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:usage_monitoring_contract_triggered_alerts, nil, name: :index_usage_monitoring_contract_triggered_alerts_on_contract_id, valid: false)
      remove_index :usage_monitoring_contract_triggered_alerts, name: :index_usage_monitoring_contract_triggered_alerts_on_contract_id, algorithm: :concurrently
    end

    add_index :usage_monitoring_contract_triggered_alerts, :contract_id, name: :index_usage_monitoring_contract_triggered_alerts_on_contract_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :usage_monitoring_contract_triggered_alerts, name: :index_usage_monitoring_contract_triggered_alerts_on_contract_id, algorithm: :concurrently, if_exists: true
  end
end
