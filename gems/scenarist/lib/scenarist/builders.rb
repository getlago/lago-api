# frozen_string_literal: true

module Scenarist
  # Setup builders: actions that create a resource from a hash of attributes, over defaults computed
  # from the name the resource is bound under.
  #
  #   setup:
  #     acme: { type: customer, currency: EUR }
  #
  # - `api`: builders that call the API. `{ "customer" => { path:, root:, defaults: ->(name) {} } }`
  #   expands into a `post` step (or `verb:`) whose body holds the attributes under `root`, and whose
  #   result is the value under `root` of the response. They need the HTTP steps.
  # - `factories`: builders for what no endpoint creates. `{ "account" => { factory: :account } }` calls
  #   `create.(context, factory, attributes)`, FactoryBot by default.
  class Builders
    FACTORY_BOT = ->(_context, factory, attributes) { ::FactoryBot.create(factory, **attributes.transform_keys(&:to_sym)) }

    def initialize(api: {}, factories: {}, create: FACTORY_BOT)
      @api = api
      @factories = factories
      @create = create
    end

    def install(config)
      @api.each do |name, builder|
        config.builder name,
          tags: [:api_builder],
          takes: %w[error],
          defaults: builder[:defaults],
          expand: ->(step, _load) { expand(step, builder) },
          call: ->(_context, step) { raise Error, "`#{step.action}` is expanded at load time" }
      end
      @factories.each do |name, builder|
        config.builder name,
          tags: [:factory_builder],
          defaults: builder[:defaults],
          call: ->(context, step) { @create.call(context, builder.fetch(:factory, name.to_sym), step.args) }
      end
    end

    private

    def expand(step, builder)
      root = builder[:root]
      options = step.options.merge("body" => root ? {root => step.args} : step.args)
      options = options.merge("response_root" => root) if root
      step.with(action: builder.fetch(:verb, "post"), args: builder.fetch(:path), options:)
    end
  end
end
