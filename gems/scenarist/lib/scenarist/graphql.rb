# frozen_string_literal: true

module Scenarist
  # GraphQL steps: `graphql` takes a query, and the options `variables` and `raw`.
  #
  #   - graphql: "query($id: ID!) { order(id: $id) { status } }"
  #     variables: { id: $order.id }
  #     expect: { status: open }
  #
  # `executor.call(context, step, query:, variables:)` runs the query and gives the response as a hash
  # with `data` and `errors` (GraphQL::HttpEndpoint, GraphQL::InProcess). The step gives the value of the
  # queried field when the query has one, else `data`; `raw` keeps the whole response.
  # `error.(errors)` gives the shape of an error for the `error` option: by default the list of errors
  # of the response.
  class GraphQL
    ERRORS = ->(errors) { errors }

    def initialize(executor:, error: ERRORS)
      @executor = executor
      @error = error
    end

    def install(config)
      config.action "graphql",
        tags: [:graphql],
        takes: %w[error expect variables raw],
        references: :none,
        validate: ->(step, at, _load) { at.call("`graphql` takes a query") unless step.args.is_a?(String) },
        call: ->(context, step) { call(context, step) }
      config.option "variables"
      config.option "raw", shared: true
      config.conflict %w[error raw], "`raw` has no effect on an error"
    end

    def call(context, step)
      result = @executor.call(context, step, query: step.args, variables: step.options.fetch("variables", {})).to_h
      errors = result["errors"]
      failed = !(errors.nil? || errors.empty?)
      # A step that expects an error compares what was answered, errors or not.
      return context.error(@error.call(errors), message: "GraphQL answered errors: #{errors.to_json}") if failed || context.expects_error?(step)
      return result if step.options["raw"]

      data = result.fetch("data")
      (data.size == 1) ? data.values.first : data
    end
  end
end
