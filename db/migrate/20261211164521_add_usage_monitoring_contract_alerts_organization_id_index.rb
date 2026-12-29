# frozen_string_literal: true

# The organization purge deletes contract alerts by `organization_id`, and the indexes that start
# with it only cover kept alerts, so the discarded ones would be scanned.
class AddUsageMonitoringContractAlertsOrganizationIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:usage_monitoring_contract_alerts, nil, name: :index_usage_monitoring_contract_alerts_on_organization_id, valid: false)
      remove_index :usage_monitoring_contract_alerts, name: :index_usage_monitoring_contract_alerts_on_organization_id, algorithm: :concurrently
    end

    add_index :usage_monitoring_contract_alerts, :organization_id, name: :index_usage_monitoring_contract_alerts_on_organization_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :usage_monitoring_contract_alerts, name: :index_usage_monitoring_contract_alerts_on_organization_id, algorithm: :concurrently, if_exists: true
  end
end
