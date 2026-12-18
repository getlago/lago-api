# frozen_string_literal: true

module Types
  module UsageMonitoring
    module ContractAlerts
      class WindowTypeEnum < Types::BaseEnum
        graphql_name "ContractAlertWindowTypeEnum"

        ::UsageMonitoring::ContractAlert::WINDOW_TYPES.each_value do |type|
          value type
        end
      end
    end
  end
end
