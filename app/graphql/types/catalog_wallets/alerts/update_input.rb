# frozen_string_literal: true

module Types
  module CatalogWallets
    module Alerts
      class UpdateInput < BaseInputObject
        graphql_name "UpdateInput"
        description "Update wallet alert input arguments. The code and the alert type cannot be changed."

        argument :id, ID, required: true

        argument :name, String, required: false

        argument :thresholds, [Types::UsageMonitoring::Alerts::ThresholdInput], required: false, description: "Replaces every threshold of the alert when sent"
      end
    end
  end
end
