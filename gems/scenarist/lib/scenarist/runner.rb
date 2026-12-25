# frozen_string_literal: true

module Scenarist
  # Runs a scenario: the hooks, then each step through its action, its bindings and its options.
  class Runner
    def self.run(scenario, host: nil)
      new(scenario, host:).run
    end

    def initialize(scenario, host: nil)
      @scenario = scenario
      @config = scenario.config
      @context = Context.new(scenario, host:)
    end

    attr_reader :context

    # A canary is a scenario built to fail: it passes when it fails with the expected text.
    def run
      return run_scenario unless @scenario.canary

      canary = @scenario.canary
      begin
        run_scenario
      rescue @config.adapter.failure_class => e
        return if e.message.include?(canary["fails_with"])

        @config.adapter.abort("Canary failed for another reason than #{canary["fails_with"].inspect}:\n#{e.message}")
      else
        @config.adapter.abort("Canary passed: #{canary["guards"]} no longer asserts anything")
      end
    end

    private

    def run_scenario
      context.run_hooks(:before_scenario)
      @scenario.steps.each_with_index do |step, index|
        context.run_hooks(:after_setup) if index == @scenario.setup_size
        run_step(step)
      end
    ensure
      context.run_hooks(:after_scenario)
    end

    # Each step aggregates its own failures, and the scenario stops after a failed step.
    def run_step(step)
      frame = "#{@config.adapter.relative_path(@scenario.file)}:#{step.line}:in '#{step.label}'"
      @config.adapter.aggregate(context.host, step.label) do
        action = @config.actions[step.action]
        options = step.options.to_h { |name, value| [name, @config.options[name]] }
        context.run_hooks(:before_step, step)
        each_option(step, options) { |option, value| option.before&.call(context, step, value) }

        resolved = resolved_step(step, action, options)
        outcome = Outcome.wrap(action.call.call(context, resolved))
        expects_error = context.expects_error?(step)
        context.abort(outcome.message) if outcome.error? && !expects_error
        context.run_hooks(:after_action, resolved, outcome)
        bind(step, outcome.value) unless expects_error

        each_option(step, options) do |option, value|
          value = context.resolve(value) if option.resolve == :after
          option.after&.call(context, resolved, value, outcome)
        end
        context.run_hooks(:after_step, resolved, outcome)
      end
    rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised with the line of the step on top
      raise with_frame(e, frame)
    end

    def each_option(step, options)
      step.options.each { |name, value| yield options[name], value if options[name] }
    end

    # The step as its action receives it: its argument and its options with their references replaced.
    # An option resolved after the action, or never, is given as written.
    def resolved_step(step, action, options)
      args = (action.references == :values) ? context.resolve(step.args) : step.args
      resolved = step.options.to_h do |name, value|
        resolve = options[name] ? options[name].resolve : :before
        [name, (resolve == :before) ? context.resolve(value) : value]
      end
      step.with(args:, options: resolved)
    end

    def bind(step, value)
      context.bind(step.name, value) if step.name
      # A run of a repeat with `as`: its result takes its place in the list bound under that name.
      (context.bindings[step.collect.first] ||= [])[step.collect.last] = value if step.collect
    end

    def with_frame(error, frame)
      [error, *(error.all_exceptions if error.respond_to?(:all_exceptions))].each do |each_error|
        each_error.set_backtrace([frame, *each_error.backtrace])
      end
      error
    end
  end
end
