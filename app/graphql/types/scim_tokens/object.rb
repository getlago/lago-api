# frozen_string_literal: true

module Types
  module ScimTokens
    class Object < Types::BaseObject
      graphql_name "ScimToken"

      field :id, ID, null: false
      field :name, String, null: false

      field :created_at, GraphQL::Types::ISO8601DateTime, null: false
      field :expires_at, GraphQL::Types::ISO8601DateTime, null: true
      field :last_used_at, GraphQL::Types::ISO8601DateTime, null: true
    end
  end
end
