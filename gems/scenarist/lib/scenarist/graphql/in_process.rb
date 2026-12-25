# frozen_string_literal: true

module Scenarist
  class GraphQL
    # Runs the queries on a schema of the graphql gem, in the process. `context.(run_context, step)` gives
    # the GraphQL context of a step, such as its current user.
    class InProcess
      def initialize(schema, context: ->(_run_context, _step) { {} })
        @schema = schema
        @context = context
      end

      def call(run_context, step, query:, variables:)
        @schema.execute(query, variables:, context: @context.call(run_context, step)).to_h
      end
    end
  end
end
