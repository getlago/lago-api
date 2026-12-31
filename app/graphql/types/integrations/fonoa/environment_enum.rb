# frozen_string_literal: true

module Types
  module Integrations
    class Fonoa
      class EnvironmentEnum < Types::BaseEnum
        graphql_name "FonoaEnvironmentEnum"

        ::Integrations::FonoaIntegration::ENVIRONMENTS.each do |environment|
          value environment
        end
      end
    end
  end
end
