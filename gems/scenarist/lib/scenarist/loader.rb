# frozen_string_literal: true

module Scenarist
  # Reads a scenario file into Scenarios, and refuses an invalid one before any step runs: unknown keys,
  # actions, options and matchers, references to names not bound before, and what each extension refuses
  # in what it declared. Each error names the file and the line.
  class Loader
    FILE_KEYS = %w[kind description tags setup steps tests canary].freeze
    TEST_KEYS = %w[description tags setup steps].freeze
    CANARY_KEYS = %w[fails_with guards].freeze

    # What an action sees of the file at load time: the values of the keys, and the names bound before its step.
    Load = Struct.new(:config, :file, :keys, :bound, keyword_init: true) do
      def key(name)
        keys[name]
      end
    end

    def initialize(config)
      @config = config
      @matching = Matching.new(config)
    end

    # One Scenario per test of `tests`, or the one Scenario of a plain file. The file is read, parsed and
    # checked once for all its tests, and a configuration with a cache keeps the result on disk.
    def load_all(file)
      source = File.read(file)
      cache = @config.cache if @config.owns?(file)
      path = cache&.path(file, source)
      cached = path && cache.read(path)
      return cached.each { |scenario| scenario.config = @config } if cached

      scenarios = parse_all(file, source)
      cache.write(path, scenarios) if path
      scenarios
    end

    # The scenarios of a file from its text, without the cache.
    def parse_all(file, source = File.read(file))
      data, lines, invalid = read(file, source)
      setups = {}
      tests = data.key?("tests") ? data["tests"].each_index.to_a : [nil]
      tests.map { |test| build(file, data, lines, test, invalid, setups) }
    end

    def load(file, test: nil)
      data, lines, invalid = read(file, File.read(file))
      test ||= 0 if data.key?("tests")
      invalid.call("the file has no test #{test}") unless test.nil? || data.fetch("tests", nil)&.[](test)
      build(file, data, lines, test, invalid, {})
    end

    private

    # The checked content of a file and its line numbers, from one parse.
    def read(file, source)
      # A value whose line is unknown is reported on the first line.
      invalid = ->(message, line = 1) { raise InvalidScenario, "#{file}:#{line || 1}: #{message}" }
      @config.policies(:source).each { |policy| policy.call(file, invalid, source) }
      data, lines = Lines.load(source, file)
      invalid.call("the file must hold a hash") unless data.is_a?(Hash)
      data = translated(data)
      validate_file(data, invalid)
      @config.policies(:data).each { |policy| policy.call(data, invalid) }
      [data, lines, invalid]
    end

    # One example of the file. `setups` keeps the checked setup steps of the file and the names they bind,
    # for the tests that share them.
    def build(file, data, lines, test, invalid, setups)
      base = test ? data["tests"][test] : data
      base_path = test ? ["tests", test] : []
      keys = merged_keys(data, test && base)
      names = bound_names(keys)
      setup, bound = setups[setup_key(keys, base, test)] ||= begin
        load = Load.new(config: @config, file:, keys:, bound: Set.new(names))
        steps = prelude_steps(keys, base, lines, base_path, invalid, load) +
          setup_steps(setup_resources(data, test), lines, invalid, load)
        checked(steps, names, invalid, load)
        [steps, load.bound.dup]
      end
      load = Load.new(config: @config, file:, keys:, bound: bound.dup)
      flow = flow_steps(base.fetch("steps", nil), lines, base_path + ["steps"], invalid, load,
        prefix: test && "test #{test + 1}")
      checked(flow, bound, invalid, load)
      steps = setup + flow

      Scenario.new(
        file:,
        description: base.fetch("description"),
        tags: (Array(data["tags"]) | Array(test && base["tags"])).map(&:to_sym),
        keys:,
        steps:,
        setup_size: setup.size,
        canary: data["canary"],
        metadata: metadata(keys),
        config: @config
      )
    end

    # Tests with the same values for the keys, and no setup or prelude of their own, have the same setup steps.
    def setup_key(keys, base, test)
      own = test && (base.fetch("setup", nil) || @config.keys.any? { |key| key.prelude && base.key?(key.name) })
      [keys, own ? test : nil]
    end

    def checked(steps, bound, invalid, load)
      steps.each { |step| validate_step(step, invalid, load) }
      validate_references(steps, bound, invalid)
    end

    ### File

    # The content of the file in the default schema: a named kind with another schema maps its content to it.
    def translated(data)
      translate = @config.kinds[data["kind"]]&.translate
      translate ? translate.call(data) : data
    end

    def validate_file(data, invalid)
      unknown = data.keys - FILE_KEYS - @config.keys.names
      invalid.call("unknown keys #{unknown}") if unknown.any?
      validate_kind(data, invalid)
      if data.key?("tests")
        validate_tests(data, invalid)
      else
        invalid.call("`description` is required") unless data["description"].is_a?(String)
      end
      invalid.call("`tags` takes a list of names") unless Array(data["tags"]).all?(String)
      invalid.call("`setup` takes a hash of named resources") unless data.fetch("setup", nil).nil? || data["setup"].is_a?(Hash)
      invalid.call("`steps` takes a list") unless data.fetch("steps", nil).nil? || data["steps"].is_a?(Array)
      validate_keys(data, :file, invalid)
      validate_canary(data, invalid)
    end

    # `kind` names the schema of the file. Without it the file is in the default schema, unless the
    # configuration requires a kind.
    def validate_kind(data, invalid)
      return if !data.key?("kind") && !@config.kind_required?
      return if @config.kinds.key?(data["kind"])

      invalid.call("`kind` must be one of #{@config.kinds.names.join(", ")}") if @config.kinds.names.any?
      invalid.call("`kind` names no registered kind: leave it out")
    end

    # `tests` holds several examples that share the `setup` of the file.
    def validate_tests(data, invalid)
      tests = data["tests"]
      invalid.call("`tests` takes a list of tests, each with a `description`") unless tests.is_a?(Array) && tests.any?
      %w[description steps].each do |key|
        invalid.call("`#{key}` goes in each test of `tests`") if data.key?(key)
      end
      test_keys = TEST_KEYS + @config.keys.select { |key| key.scopes.include?(:test) }.map(&:name)
      tests.each_with_index do |test, index|
        label = "test #{index + 1}"
        invalid.call("#{label} must be a hash") unless test.is_a?(Hash)
        unknown = test.keys - test_keys
        invalid.call("#{label}: unknown keys #{unknown}") if unknown.any?
        invalid.call("#{label}: `description` is required") unless test["description"].is_a?(String)
        invalid.call("#{label}: `tags` takes a list of names") unless Array(test["tags"]).all?(String)
        invalid.call("#{label}: `setup` takes a hash of named resources") unless test.fetch("setup", nil).nil? || test["setup"].is_a?(Hash)
        both = (data.fetch("setup", nil) || {}).keys & (test.fetch("setup", nil) || {}).keys
        invalid.call("#{label}: the `setup` of the file already binds #{both}") if both.any?
        invalid.call("#{label}: `steps` takes a list") unless test["steps"].is_a?(Array)
        validate_keys(test, :test, ->(message, line = 1) { invalid.call("#{label}: #{message}", line) })
      end
      duplicates = tests.map { |test| test["description"] }.tally.select { |_, count| count > 1 }.keys
      invalid.call("each test needs its own `description`: #{duplicates}") if duplicates.any?
    end

    # Each key an extension declared is validated by it.
    def validate_keys(data, scope, invalid)
      @config.keys.each do |key|
        next unless data.key?(key.name) && key.scopes.include?(scope)

        key.validate&.call(data[key.name], ->(message) { invalid.call(message) })
      end
    end

    def validate_canary(data, invalid)
      canary = data["canary"]
      return if canary.nil?
      return if canary.is_a?(Hash) && canary.keys.sort == CANARY_KEYS && canary.values.all?(String)

      invalid.call("`canary` takes `guards` (the mechanism) and `fails_with` (a text of the expected failure)")
    end

    # The value of each declared key for one example: the one of the file, combined with the one of its test.
    def merged_keys(data, test)
      @config.keys.to_h do |key|
        own = test && key.scopes.include?(:test) && test.key?(key.name)
        value = if key.merge == :merge
          (data.fetch(key.name, nil) || key.default || {}).merge((own && test[key.name]) || {})
        elsif own
          test[key.name]
        else
          data.fetch(key.name, key.default)
        end
        [key.name, value]
      end
    end

    def bound_names(keys)
      @config.keys.flat_map { |key| key.binds ? key.binds.call(keys[key.name]) : [] }
    end

    def metadata(keys)
      @config.keys.reduce({}) do |metadata, key|
        key.metadata ? metadata.merge(key.metadata.call(keys[key.name]) || {}) : metadata
      end
    end

    ### Steps

    # The steps a key runs before the setup, such as a move of the clock.
    def prelude_steps(keys, base, lines, base_path, invalid, load)
      @config.keys.flat_map do |key|
        next [] unless key.prelude && !keys[key.name].nil?

        line = (base.key?(key.name) && lines.at(*base_path, key.name)) || lines.at(key.name)
        key.prelude.call(keys[key.name]).map do |step|
          build_step(step.fetch(:action), step[:args], step.fetch(:options, {}), line, step.fetch(:label, key.name), invalid, load)
        end
      end
    end

    # The `setup` resources of the file, then the ones of the test, with the path of each in the file.
    def setup_resources(data, test)
      shared = (data.fetch("setup", nil) || {}).to_h { |name, resource| [name, [resource, ["setup", name]]] }
      return shared unless test

      own = (data["tests"][test].fetch("setup", nil) || {}).to_h { |name, resource| [name, [resource, ["tests", test, "setup", name]]] }
      shared.merge(own)
    end

    # A `setup` resource is a step bound under its name. Its keys are the attributes of its action,
    # except `type` and the options that declare themselves for `setup`.
    def setup_steps(resources, lines, invalid, load)
      options = @config.options.select { |option| option.in_setup == true }.map(&:name)
      refused = @config.options.select { |option| option.in_setup.is_a?(String) }
      resources.map do |name, (resource, path)|
        line = lines.at(*path)
        # YAML reads some bare words (`on`, `yes`) as booleans.
        unless name.is_a?(String) && REFERENCE.match?("$#{name}")
          invalid.call("`#{name}` is not a valid name: quote it or pick another", line)
        end
        action, args, own = case resource
        when nil then [name, nil, {}]
        when String then [resource, nil, {}]
        when Hash
          refused.each { |option| invalid.call("`#{name}`: #{option.in_setup}", line) if resource.key?(option.name) }
          [resource.fetch("type", name), resource.except("type", *options), resource.slice(*options)]
        else [name, resource, {}]
        end
        build_step(action, args, own, line, "setup #{name} (#{action})", invalid, load, name:)
      end
    end

    def flow_steps(flow, lines, path, invalid, load, prefix: nil)
      (flow || []).each_with_index.flat_map do |step, index|
        line = lines.at(*path, index)
        label = [prefix, "step #{index + 1}"].compact.join(" ")
        step = {step => nil} if step.is_a?(String)
        invalid.call("#{label} must be a hash or an action name", line) unless step.is_a?(Hash)
        repeated(step, label, line, invalid).map do |each_step, each_label, collect|
          built = flow_step(each_step, each_label, line, invalid, load)
          next built unless collect

          load.bound << collect.first
          built.with(collect:)
        end
      end
    end

    def flow_step(step, label, line, invalid, load)
      # A name can be an action and an option: next to another action, it is the option.
      actions = step.keys & @config.actions.names
      actions -= @config.options.names if actions.size > 1
      invalid.call("#{label} must have exactly one action: #{step.keys}", line) unless actions.size == 1
      action = actions.first
      label = "#{label} (#{action})"
      @config.conflicts.each do |keys, reason|
        invalid.call("#{label}: #{keys.map { |key| "`#{key}`" }.join(" and ")} cannot go together: #{reason}", line) if (keys - step.keys).empty?
      end
      build_step(action, step[action], step.except(action), line, label, invalid, load)
    end

    # `repeat: 3` with `step:` runs the step 3 times, with `$index` replaced by 0, 1 then 2. With `as`,
    # the results are bound as a list under that name, in the order of the runs.
    def repeated(step, label, line, invalid)
      return [[step, label]] unless step.key?("repeat")

      times = step["repeat"]
      inner = step["step"]
      inner = {inner => nil} if inner.is_a?(String)
      unless times.is_a?(Integer) && times.positive? && inner.is_a?(Hash) && (step.keys - %w[as]).sort == %w[repeat step]
        invalid.call("#{label}: `repeat` takes a number of times from 1, a `step`, and optionally `as`", line)
      end
      if step.key?("as") && !NAME.match?(step["as"].to_s)
        invalid.call("#{label}: `as` of a repeat takes a name, without `$index`", line)
      end
      invalid.call("#{label}: a repeated step cannot repeat", line) if inner.key?("repeat")
      if inner.key?("as") && !inner["as"].to_s.match?(INDEX)
        invalid.call("#{label}: `as` of a repeated step needs `$index`, or each run replaces the one before", line)
      end

      Array.new(times) do |index|
        [with_index(inner, index), "#{label}.#{index}", step["as"] && [step["as"], index]]
      end
    end

    # `$index` alone is the number; inside a text, its digits.
    def with_index(value, index)
      case value
      when Hash then value.to_h { |key, each_value| [with_index(key, index), with_index(each_value, index)] }
      when Array then value.map { |item| with_index(item, index) }
      when "$index" then index
      when String then value.gsub(INDEX, index.to_s)
      else value
      end
    end

    # One step: its options are accepted by its action and validated by their owners, then applied; its
    # argument takes the defaults of its action; its action can expand it into another step.
    def build_step(written, args, options, line, label, invalid, load, name: nil)
      action = @config.actions[written]
      invalid.call("#{label}: unknown action `#{written}`", line) unless action
      at = ->(message) { invalid.call("#{label}: #{message}", line) }
      step = Step.new(action: written, args:, options:, name:, line:, label:)
      unknown = options.keys - @config.allowed_options(action, step, load)
      at.call("`#{written}` does not take #{unknown}") if unknown.any?
      options.each { |key, value| @config.options[key].validate&.call(step, value, at, load) }
      options.each { |key, value| step = @config.options[key].apply.call(step, value) if @config.options[key].apply }
      step = step.with(name:) if name
      step = step.with(name: written) if step.name.nil? && action.binds == true

      step = step.with(args: attributes(action, step, at)) if action.args == :hash
      if action.expand
        begin
          step = action.expand.call(step, load)
        rescue ArgumentError => e
          at.call(e.message)
        end
      end
      load.bound << step.name if step.name
      step
    end

    def attributes(action, step, at)
      args = step.args || {}
      at.call("`#{step.action}` takes a hash of attributes") unless args.is_a?(Hash)
      action.defaults ? action.defaults.call(step.name).merge(args) : args
    end

    def validate_step(step, invalid, load)
      action = @config.actions[step.action]
      invalid.call("#{step.label}: unknown action `#{step.action}`", step.line) unless action
      at = ->(message) { invalid.call("#{step.label}: #{message}", step.line) }
      action.validate&.call(step, at, load)
      References.each_string([step.args, resolved_options(step)]) do |value|
        @config.resolvers.each do |resolver|
          resolver.validate&.call(value, at) if value.start_with?(resolver.name)
        end
      end
    end

    # Every reference names a name bound by a key or by an earlier step.
    def validate_references(steps, bound, invalid)
      bound = Set.new(bound)
      steps.each do |step|
        at = ->(message) { invalid.call("#{step.label}: #{message}", step.line) }
        references(step).each do |reference|
          name = References.name(reference)
          at.call("`#{reference}` is not a valid reference") unless name
          at.call("`#{reference}`: no resource or step is bound as `#{name}` before") unless bound.include?(name)
        end
        bound << step.name if step.name
        bound << step.collect.first if step.collect
      end
    end

    def references(step)
      mode = @config.actions[step.action].references
      own = case mode
      when :none then []
      when :path then References.in_text(step.args)
      when Proc then mode.call(step.args)
      else References.full(step.args)
      end
      own + References.full(resolved_options(step))
    end

    # The options whose values are resolved: an option resolved never holds a plain text.
    def resolved_options(step)
      step.options.reject { |name, _| @config.options[name]&.resolve == false }
    end
  end
end
