# frozen_string_literal: true

module Types
  module UsageMonitoring
    module ContractAlerts
      class WindowInput < BaseInputObject
        graphql_name "ContractAlertWindowInput"

        argument :type, WindowTypeEnum, required: true
      end
    end
  end
end
