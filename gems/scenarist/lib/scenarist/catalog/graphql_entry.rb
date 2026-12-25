# frozen_string_literal: true

module Scenarist
  class Catalog
    # Catalog entries that stand for a `graphql` step.
    #
    #   - { name: get_order, graphql: "query($id: ID!) { order(id: $id) { status } }" }
    #
    # Each argument of the step is a variable of the query, or all of them together are the one
    # variable named by `variable`.
    class GraphQLEntry
      attr_reader :label

      def initialize(label: "a GraphQL action")
        @label = label
      end

      def name
        :graphql
      end

      def key
        "graphql"
      end

      def keys
        %w[graphql variable]
      end

      def filled
        %w[variables]
      end

      def target(_definition)
        "graphql"
      end

      def validate(definition, at)
        at.call("`graphql` takes a query") unless definition["graphql"].is_a?(String)
      end

      def expand(_name, definition, args, step)
        step.with(action: "graphql", args: definition["graphql"], options: step.options.merge("variables" => variables(definition, args)))
      end

      def variables(definition, args)
        definition["variable"] ? {definition["variable"] => args} : args
      end
    end
  end
end
