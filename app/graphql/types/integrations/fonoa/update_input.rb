# frozen_string_literal: true

module Types
  module Integrations
    class Fonoa
      class UpdateInput < Types::BaseInputObject
        graphql_name "UpdateFonoaIntegrationInput"

        argument :id, ID, required: false

        argument :code, String, required: false
        argument :name, String, required: false

        argument :api_key, String, required: false
        argument :environment, Types::Integrations::Fonoa::EnvironmentEnum, required: false
        argument :lookup_enabled, Boolean, required: false
      end
    end
  end
end
