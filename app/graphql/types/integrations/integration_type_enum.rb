# frozen_string_literal: true

module Types
  module Integrations
    class IntegrationTypeEnum < Types::BaseEnum
      graphql_name "IntegrationTypeEnum"

      Organization::INTEGRATIONS.each do |type|
        value type
      end
    end
  end
end
