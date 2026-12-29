# frozen_string_literal: true

class AddWindowTypeToUsageMonitoringContractAlerts < ActiveRecord::Migration[8.1]
  def change
    create_enum :usage_monitoring_contract_alert_window_type, %w[contract_interval lifetime]

    add_column :usage_monitoring_contract_alerts, :window_type, :enum,
      enum_type: :usage_monitoring_contract_alert_window_type,
      default: "contract_interval",
      null: false,
      if_not_exists: true
  end
end
