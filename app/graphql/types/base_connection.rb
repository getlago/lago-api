# frozen_string_literal: true

module Types
  class BaseConnection < Types::BaseObject
    graphql_name "BaseConnection"

    # add `nodes` and `pageInfo` fields, as well as `edge_type(...)` and `node_nullable(...)` overrides
    include GraphQL::Types::Relay::ConnectionBehaviors
  end
end
