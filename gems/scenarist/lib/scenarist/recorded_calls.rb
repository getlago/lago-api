# frozen_string_literal: true

module Scenarist
  # Calls the application makes to the outside, recorded and read by a step. One use of the extension
  # declares one recorder, and the step named after it:
  #
  #   - webhooks: { types: [order.*] }
  #     expect: [{ webhook_type: order.created }]
  #
  # The step gives the calls recorded since the previous step of the same name (since the end of the
  # setup, for the first one), of the types asked. `type_key` names the key of a call that holds its
  # type, and `types` is a glob pattern list.
  # - `start.(context, recorder)` runs before each scenario and sets the recording up: it calls
  #   `recorder.record(context, call)` for each call (RecordedCalls::WebMock.capture does it for HTTP);
  # - `types.call` gives the known types, so that a pattern that matches none is refused at load time;
  # - `validate.(step, at, load)` adds a load-time check.
  class RecordedCalls
    KEYS = %w[types].freeze

    attr_reader :name

    def initialize(name:, type_key:, types: nil, start: nil, validate: nil)
      @name = name
      @type_key = type_key
      @types = types
      @start = start
      @validate = validate
    end

    def extension_name
      "#{self.class.name}(#{@name})"
    end

    def install(config)
      config.action @name,
        tags: [:recorded_calls],
        takes: %w[expect],
        validate: method(:validate),
        call: ->(context, step) { take(context, step.args) }
      config.before_scenario { |context| @start&.call(context, self) }
      config.after_setup { |context| state(context)[:cursor] = state(context)[:calls].size }
    end

    def record(context, call)
      state(context)[:calls] << call
    end

    # Whether the scenario reads this recorder.
    def used?(context)
      context.scenario.steps.any? { |step| step.action == @name }
    end

    private

    def state(context)
      state = context.state(self)
      state[:calls] ||= []
      state[:cursor] ||= 0
      state
    end

    def take(context, args)
      patterns = (args || {}).fetch("types", ["*"])
      state = state(context)
      taken = state[:calls][state[:cursor]..]
      state[:cursor] = state[:calls].size
      taken.select { |call| patterns.any? { |pattern| File.fnmatch(pattern, call[@type_key].to_s) } }
    end

    def validate(step, at, load)
      args = step.args || {}
      at.call("`#{@name}` takes `types`") unless args.is_a?(Hash) && (args.keys - KEYS).empty?
      @validate&.call(step, at, load)
      types = args.fetch("types", ["*"])
      at.call("`types` takes a list of patterns") unless types.is_a?(Array) && types.all?(String)
      known = @types&.call
      return unless known

      types.each do |pattern|
        at.call("`#{pattern}` matches no #{@name} type") if known.none? { |type| File.fnmatch(pattern, type) }
      end
    end
  end
end
