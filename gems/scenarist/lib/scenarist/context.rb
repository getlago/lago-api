# frozen_string_literal: true

module Scenarist
  # The state of one running scenario, given to every action and hook: the bindings, a store per
  # extension, and the helpers to resolve values, compare them and report a failure. `host` is the
  # running example of the test framework: the core never calls it, extensions do.
  class Context
    attr_reader :scenario, :config, :host, :bindings, :matching

    def initialize(scenario, host:)
      @scenario = scenario
      @config = scenario.config
      @host = host
      @bindings = {}
      @states = {}
      @matching = Matching.new(@config)
    end

    def adapter
      config.adapter
    end

    # The store of one extension for this scenario.
    def state(owner)
      @states[owner] ||= {}
    end

    def bind(name, value)
      @bindings[name] = value
    end

    ### Values

    # A value with every reference and every resolver string replaced.
    def resolve(value)
      case value
      when Hash then value.to_h { |key, each_value| [key, resolve(each_value)] }
      when Array then value.map { |item| resolve(item) }
      when String then resolve_string(value)
      else value
      end
    end

    def dereference(reference)
      match = REFERENCE.match(reference)
      raise InvalidScenario, "`#{reference}` is not a valid reference" unless match

      value = @bindings.fetch(match[:name]) { raise InvalidScenario, "`#{reference}`: nothing is bound as `#{match[:name]}`" }
      return value unless match[:path]

      match[:path].split(".").reduce(plain(value)) do |object, key|
        object.is_a?(Array) ? object.fetch(Integer(key)) : object.fetch(key)
      rescue IndexError, ArgumentError, TypeError, NoMethodError
        raise InvalidScenario, "#{reference}: no `#{key}` in #{object.inspect[0, 300]}"
      end
    end

    # A text with each reference replaced by its value, which the block can escape.
    def interpolate(text)
      text.gsub(PATH_REFERENCE) do |reference|
        value = dereference(reference).to_s
        block_given? ? yield(value) : value
      end
    end

    # A value as plain data: normalized values, string keys.
    def plain(value)
      _, normalizer = config.normalizers.find { |type, _| type === value }
      return plain(normalizer.call(value)) if normalizer

      case value
      when Hash then value.to_h { |key, each_value| [key.to_s, plain(each_value)] }
      when Array then value.map { |item| plain(item) }
      else value
      end
    end

    ### Checks

    # Compares a value with an expected one, and reports a failure that the step aggregates.
    def match(label, actual, expected, because: nil)
      expected = plain(expected)
      projected = matching.project(plain(actual), expected)
      return if projected == expected

      explanation = because ? "\nBecause:\n#{because.gsub(/^/, "  ")}" : ""
      fail("#{label} does not match.#{explanation}\nExpected: #{expected.inspect}\nActual:   #{projected.inspect}",
        expected:, actual: projected)
    end

    # Reports a failed check. The step goes on, and fails at its end.
    def fail(message, expected: nil, actual: nil)
      adapter.fail(host, message, expected:, actual:)
    end

    # Stops the step with a failure.
    def abort(message)
      adapter.abort(message)
    end

    # What an action answers when its call gave an error: the step fails with the message, unless it expected one.
    def error(shape, message:)
      Outcome.new(error: shape, message:)
    end

    # Whether the step has an option that expects an error.
    def expects_error?(step)
      step.options.each_key.any? { |name| config.options[name]&.expects_error }
    end

    ### Hooks

    def run_hooks(event, *arguments)
      config.hooks(event).each { |hook| hook.call(self, *arguments) }
    end

    # Runs the block inside the hooks of an event, the first registered outermost. A hook receives the
    # context, the arguments and the block to go on.
    def around(event, *arguments, &block)
      chain = config.hooks(event).reverse.reduce(block) do |inner, hook|
        -> { hook.call(self, *arguments, inner) }
      end
      chain.call
    end

    private

    def resolve_string(value)
      return dereference(value) if value.start_with?("$")

      resolver = config.resolvers.find { |each_resolver| value.start_with?(each_resolver.name) }
      resolver ? resolver.resolve.call(value, self) : value
    end
  end
end
