# frozen_string_literal: true

module Scenarist
  # Calls the application makes to the outside, recorded and read by a step. One use of the extension
  # declares one recorder, and the step named after it:
  #
  #   - notifications:
  #     expect: [{ event: order.shipped }]
  #
  # The step gives the calls recorded since the previous step of the same name (since the end of the
  # setup, for the first one).
  # - `start.(context, recorder)` runs before each scenario and sets the recording up: it calls
  #   `recorder.record(context, call)` for each call (RecordedCalls::WebMock.capture does it for HTTP);
  # - `filter` gives the step an argument that keeps some of the calls: an object with
  #   `validate(name, args, at)` at load time and `call(calls, args)` when the step runs
  #   (RecordedCalls::Patterns keeps the calls whose field matches a pattern). Without one the step
  #   takes no argument;
  # - `validate.(step, at, load)` adds a load-time check.
  class RecordedCalls
    attr_reader :name

    def initialize(name:, start: nil, filter: nil, validate: nil)
      @name = name
      @start = start
      @filter = filter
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
      state = state(context)
      taken = state[:calls][state[:cursor]..]
      state[:cursor] = state[:calls].size
      @filter ? @filter.call(taken, args) : taken
    end

    def validate(step, at, load)
      if @filter
        @filter.validate(@name, step.args, at)
      elsif !step.args.nil?
        at.call("`#{@name}` takes no argument")
      end
      @validate&.call(step, at, load)
    end
  end
end
