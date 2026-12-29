# frozen_string_literal: true

module Types
  module CatalogWallets
    module Alerts
      class CreateInput < BaseInputObject
        graphql_name "CreateInput"
        description "Create wallet alert input arguments"

        argument :alert_type, Types::CatalogWallets::Alerts::AlertTypeEnum, required: true
        argument :code, String, required: true
        argument :name, String, required: false

        argument :thresholds, [Types::UsageMonitoring::Alerts::ThresholdInput], required: true
      end
    end
  end
end
