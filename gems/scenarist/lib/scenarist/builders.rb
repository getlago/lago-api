# frozen_string_literal: true

module Scenarist
  # Setup builders: actions that create a resource from a hash of attributes, over defaults computed
  # from the name the resource is bound under.
  #
  #   setup:
  #     first: { type: order, quantity: 2 }
  #
  # - `steps`: builders that stand for another step. `{ "order" => { step: ->(attributes) {}, defaults: } }`
  #   becomes, when the file is loaded, the step that `step` gives, written as in a file: a hash whose
  #   first key is the action and whose other keys are options, such as
  #   `{ "post" => "/orders", "body" => attributes }`. `takes` lists the options the builder accepts
  #   (`error`), and `tags` the tags other options attach to.
  # - `factories`: builders that create the resource in the process. `{ "account" => { factory: :account } }`
  #   calls `create.(context, factory, attributes)` (Builders::FACTORY_BOT).
  class Builders
    FACTORY_BOT = ->(_context, factory, attributes) { ::FactoryBot.create(factory, **attributes.transform_keys(&:to_sym)) }

    def initialize(steps: {}, factories: {}, create: nil)
      raise ConfigurationError, "`factories` need `create`: what creates a resource from a factory and attributes" if factories.any? && create.nil?

      @steps = steps
      @factories = factories
      @create = create
    end

    def install(config)
      @steps.each do |name, builder|
        config.builder name,
          tags: [:step_builder, *builder.fetch(:tags, [])],
          takes: builder.fetch(:takes, []),
          defaults: builder[:defaults],
          expand: ->(step, _load) { expand(step, builder.fetch(:step).call(step.args)) },
          call: ->(_context, step) { raise Error, "`#{step.action}` is expanded at load time" }
      end
      @factories.each do |name, builder|
        config.builder name,
          tags: [:factory_builder, *builder.fetch(:tags, [])],
          defaults: builder[:defaults],
          call: ->(context, step) { @create.call(context, builder.fetch(:factory, name.to_sym), step.args) }
      end
    end

    private

    def expand(step, written)
      action, args = written.first
      step.with(action:, args:, options: step.options.merge(written.drop(1).to_h))
    end
  end
end
