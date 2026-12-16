# frozen_string_literal: true

module Types
  module Integrations
    module Nango
      class ConnectSession < Types::BaseObject
        graphql_name "NangoConnectSession"
        description "Short-lived Nango session the front exchanges for a connection of the organization"

        field :expires_at, GraphQL::Types::ISO8601DateTime, null: true
        field :provider_config_key, String, null: false, description: "The Nango integration to authorize"
        field :token, String, null: false
      end
    end
  end
end
