# frozen_string_literal: true

module Types
  module CatalogWallets
    module Alerts
      class AlertTypeEnum < Types::BaseEnum
        graphql_name "WalletAlertTypeEnum"

        ::UsageMonitoring::CatalogWalletAlertSettings::ALERT_TYPES.each_value do |alert_type|
          value alert_type
        end
      end
    end
  end
end
