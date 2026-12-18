# frozen_string_literal: true

module Types
  module UsageMonitoring
    module ContractAlerts
      class WindowObject < Types::BaseObject
        graphql_name "ContractAlertWindow"

        field :type, WindowTypeEnum, null: false
      end
    end
  end
end
