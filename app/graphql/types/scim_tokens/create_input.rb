# frozen_string_literal: true

module Types
  module ScimTokens
    class CreateInput < Types::BaseInputObject
      graphql_name "CreateScimTokenInput"

      argument :expires_at, GraphQL::Types::ISO8601DateTime, required: false
      argument :name, String, required: true
    end
  end
end
