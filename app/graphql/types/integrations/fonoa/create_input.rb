# frozen_string_literal: true

module Types
  module Integrations
    class Fonoa
      class CreateInput < Types::BaseInputObject
        graphql_name "CreateFonoaIntegrationInput"

        argument :code, String, required: true
        argument :name, String, required: true

        argument :api_key, String, required: true
        argument :environment, Types::Integrations::Fonoa::EnvironmentEnum, required: true
        argument :lookup_enabled, Boolean, required: false
      end
    end
  end
end
