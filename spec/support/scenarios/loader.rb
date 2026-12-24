# frozen_string_literal: true

module Scenarios
  # Reads a scenario file into a Scenario, and refuses an invalid one before
  # any request: unknown keys, actions and options, references to names not
  # bound before, unknown flags, permissions, webhook or activity types and
  # formats. Each error names the file and the line of the step.
  module Loader
    module_function

    NAME = /\A[a-z_][a-z0-9_]*\z/
    INDEX = /\$index\b/

    CACHE_DIR = File.expand_path("../../../tmp/cache/scenarios", __dir__)
    CACHED_ROOT = File.expand_path("../../scenarios", __dir__)

    # One Scenario per test of `tests`, or the one Scenario of a plain file. The file is read and parsed once
    # for all its tests. A file under spec/scenarios is cached in tmp/ by its content and the loader's inputs,
    # since parsing and checking cost more than a millisecond.
    def load_all(file)
      source = File.read(file)
      cache = cache_path(file, source)
      cached = cache && read_cache(cache)
      return cached if cached

      scenarios = parse_all(file, source)
      write_cache(cache, scenarios) if cache
      scenarios
    end

    # The checks of the whole file and the shared setup run once, not once per test.
    def parse_all(file, source)
      source, data, lines = read(file, source)
      invalid = invalid_for(file)
      check_file(source, data, invalid)
      setups = {}
      tests = data.key?("tests") ? data["tests"].each_index.to_a : [nil]
      tests.map { |test| build_test(file, data, lines, test, invalid, setups) }
    end

    def load(file, test: nil)
      source, data, lines = read(file)
      invalid = invalid_for(file)
      check_file(source, data, invalid)
      test ||= 0 if data.key?("tests")
      invalid.call("the file has no test #{test}") unless test.nil? || data["tests"][test]
      build_test(file, data, lines, test, invalid, {})
    end

    def cache_path(file, source)
      file = File.expand_path(file)
      return unless file.start_with?("#{CACHED_ROOT}/")

      File.join(CACHE_DIR, "#{Digest::SHA256.hexdigest("#{cache_version}\0#{file}\0#{source}")}.marshal")
    end

    def read_cache(path)
      Marshal.load(File.binread(path)) # rubocop:disable Security/MarshalLoad
    rescue Errno::ENOENT, TypeError, ArgumentError
      nil
    end

    # Written to a temporary file then renamed, so that parallel runs never read half a file.
    def write_cache(path, scenarios)
      FileUtils.mkdir_p(CACHE_DIR)
      temp = "#{path}.#{Process.pid}.tmp"
      File.binwrite(temp, Marshal.dump(scenarios))
      File.rename(temp, path)
    rescue SystemCallError, TypeError
      nil
    end

    # What a load depends on besides the file: the runner's code, the actions and the app lists it checks
    # names against. A change to any of them builds every cached file again.
    def cache_version
      @cache_version ||= Digest::SHA256.hexdigest([ # rubocop:disable ThreadSafety/ClassInstanceVariable -- same value in every thread
        *Dir[File.expand_path("../scenarios{.rb,/*.rb,/*.yml}", __dir__)].sort.map { File.read(it) },
        FeatureFlag::DEFINITION.keys, Organization::PREMIUM_INTEGRATIONS, Permission::DATA.keys,
        SendWebhookJob::WEBHOOK_SERVICES.keys, Clickhouse::ActivityLog::ACTIVITY_TYPES.values
      ].join("\0"))
    end

    # The text of the file, its data as YAML.safe_load_file reads it (aliases allowed), and its line numbers,
    # from one parse: the parse costs more than the rest of the load.
    def read(file, source = File.read(file))
      [source, *Lines.load(source, file)]
    end

    def invalid_for(file)
      ->(message, line = 1) { raise InvalidScenario, "#{file}:#{line}: #{message}" }
    end

    def check_file(source, data, invalid)
      invalid.call("the file must start with a comment: what it checks and the code that decides it") unless source.start_with?("#")
      invalid.call("the file must hold a hash") unless data.is_a?(Hash)
      validate_top_level(data, invalid)
    end

    # `setups` keeps the checked setup steps of the file by interface, time and organization, for the tests
    # that share them.
    def build_test(file, data, lines, test, invalid, setups)
      base = test ? data["tests"][test] : data
      base_path = test ? ["tests", test] : []
      api_version = base.fetch("api_version") { data.fetch("api_version", 1) }
      via = base.fetch("via") { data.fetch("via", nil) }
      organization = (data.fetch("organization", nil) || {}).merge((test && base["organization"]) || {})
      organizations = organization.key?("sandbox") ? %w[organization sandbox] : %w[organization]
      at_path = (test && base.key?("at")) ? base_path : []
      own_setup = test if test && base.fetch("setup", nil)

      setup, bound = setups[[at_path, api_version, organization, own_setup]] ||= begin
        steps = start_steps(test ? base.fetch("at", data["at"]) : data["at"], lines, at_path, invalid, api_version) +
          setup_steps(setup_resources(data, test), lines, invalid, api_version)
        checked_steps(steps, Set.new(organizations), organization, invalid)
      end
      flow = flow_steps(base.fetch("steps", nil), lines, base_path + ["steps"], invalid, api_version, via:, prefix: test && "test #{test + 1}")
      steps = setup + checked_steps(flow, bound, organization, invalid).first

      Scenario.new(
        file:,
        description: base.fetch("description"),
        tags: (Array(data["tags"]) | Array(test && base["tags"])).map(&:to_sym),
        organization:,
        api_version:,
        steps:,
        setup_size: setup.size,
        pins: (test && base["pins"]) || data["pins"],
        canary: data["canary"],
        webhooks: steps.any? { |step| step["action"] == "webhooks" },
        activity_logs: steps.any? { |step| step["action"] == "activity_logs" }
      )
    end

    # Expands the default params of the steps and checks them, from the names `bound` before them.
    # Returns the steps and the names bound after them.
    def checked_steps(steps, bound, organization, invalid)
      steps = with_default_params(steps, bound.dup, invalid)
      steps.each { |step| validate_step(step, organization, invalid) }
      validate_references(steps, bound.dup, invalid)
      after = bound.dup
      steps.each do |step|
        after << step["name"] if step["name"]
        after << step["collect"].first if step["collect"]
      end
      [steps, after.freeze]
    end

    def validate_top_level(data, invalid)
      unknown = data.keys - TOP_LEVEL_KEYS
      invalid.call("unknown keys #{unknown}") if unknown.any?
      invalid.call("`kind` must be one of #{KINDS.join(", ")}") unless KINDS.include?(data["kind"])
      if data.key?("tests")
        validate_tests(data, invalid)
      else
        invalid.call("`description` is required") unless data["description"].is_a?(String)
      end
      invalid.call("`tags` takes a list of names") unless Array(data["tags"]).all?(String)
      validate_interface(data, "", invalid)
      invalid.call("`setup` takes a hash of named resources") unless data.fetch("setup", nil).nil? || data["setup"].is_a?(Hash)
      invalid.call("`steps` takes a list") unless data.fetch("steps", nil).nil? || data["steps"].is_a?(Array)
      validate_organization(data.fetch("organization", nil) || {}, invalid)
      Rules.check(data, invalid)
    end

    # `tests` holds several examples that share the `setup` of the file. The `organization` of a test replaces
    # the keys of the file one that it names.
    def validate_tests(data, invalid)
      tests = data["tests"]
      invalid.call("`tests` takes a list of tests, each with a `description`") unless tests.is_a?(Array) && tests.any?
      %w[description steps].each do |key|
        invalid.call("`#{key}` goes in each test of `tests`") if data.key?(key)
      end
      tests.each_with_index do |test, index|
        label = "test #{index + 1}"
        invalid.call("#{label} must be a hash") unless test.is_a?(Hash)
        unknown = test.keys - TEST_KEYS
        invalid.call("#{label}: unknown keys #{unknown}") if unknown.any?
        invalid.call("#{label}: `description` is required") unless test["description"].is_a?(String)
        invalid.call("#{label}: `tags` takes a list of names") unless Array(test["tags"]).all?(String)
        invalid.call("#{label}: `setup` takes a hash of named resources") unless test.fetch("setup", nil).nil? || test["setup"].is_a?(Hash)
        both = (data.fetch("setup", nil) || {}).keys & (test.fetch("setup", nil) || {}).keys
        invalid.call("#{label}: the `setup` of the file already binds #{both}") if both.any?
        invalid.call("#{label}: `steps` takes a list") unless test["steps"].is_a?(Array)
        validate_interface(test, "#{label}: ", invalid)
        if test.key?("organization")
          validate_organization(test["organization"] || {}, ->(message, line = 1) { invalid.call("#{label}: #{message}", line) })
        end
        Rules.check_pins(test, invalid)
      end
      duplicates = tests.map { it["description"] }.tally.select { |_, count| count > 1 }.keys
      invalid.call("each test needs its own `description`: #{duplicates}") if duplicates.any?
    end

    # `api_version` and `via` of a file or a test: the interface its action steps run through.
    def validate_interface(data, label, invalid)
      if data.key?("api_version") && !API_VERSIONS.include?(data["api_version"])
        invalid.call("#{label}`api_version` must be one of #{API_VERSIONS.join(", ")}")
      end
      invalid.call("#{label}`via` must be one of #{Aliases::VIAS.join(", ")}") if data.key?("via") && !Aliases::VIAS.include?(data["via"])
    end

    def validate_organization(organization, invalid)
      invalid.call("`organization` takes a hash") unless organization.is_a?(Hash)
      unknown = organization.keys - ORGANIZATION_KEYS
      invalid.call("unknown `organization` keys #{unknown}") if unknown.any?
      flags = organization.fetch("feature_flags", [])
      unless flags.is_a?(Array) && (flags - FeatureFlag::DEFINITION.keys).empty?
        invalid.call("`feature_flags` takes a list of #{FeatureFlag::DEFINITION.keys.join(", ")}")
      end
      integrations = organization.fetch("premium_integrations", [])
      unless integrations.is_a?(Array) && (integrations - Organization::PREMIUM_INTEGRATIONS).empty?
        invalid.call("`premium_integrations` takes a list of Organization::PREMIUM_INTEGRATIONS")
      end
      sandbox = organization.fetch("sandbox", {})
      unless sandbox.is_a?(Hash) && (sandbox.keys - SANDBOX_KEYS).empty?
        invalid.call("`sandbox` takes #{SANDBOX_KEYS.join(", ")}")
      end
      sandbox_flags = sandbox.fetch("feature_flags", [])
      unless sandbox_flags.is_a?(Array) && (sandbox_flags - FeatureFlag::DEFINITION.keys).empty?
        invalid.call("the `feature_flags` of `sandbox` take a list of #{FeatureFlag::DEFINITION.keys.join(", ")}")
      end
      sandbox_integrations = sandbox.fetch("premium_integrations", [])
      unless sandbox_integrations.is_a?(Array) && (sandbox_integrations - Organization::PREMIUM_INTEGRATIONS).empty?
        invalid.call("the `premium_integrations` of `sandbox` take a list of Organization::PREMIUM_INTEGRATIONS")
      end
      %w[premium webhook_endpoint self_serve].each do |key|
        invalid.call("`#{key}` takes true or false") if organization.key?(key) && ![true, false].include?(organization[key])
      end
    end

    # The `setup` resources, as steps bound under their name.
    # The `setup` of the file, then the `setup` of the test. A test cannot rebind a name of the file.
    def setup_resources(data, test)
      shared = (data.fetch("setup", nil) || {}).to_h { |name, resource| [name, [resource, ["setup", name]]] }
      return shared unless test

      own = (data["tests"][test].fetch("setup", nil) || {}).to_h { |name, resource| [name, [resource, ["tests", test, "setup", name]]] }
      shared.merge(own)
    end

    # `at:` on the file or a test moves the clock before the setup, so that every setup resource is created
    # at that time: a hash has no order, so the setup resources take no `at` of their own.
    def start_steps(time, lines, base_path, invalid, api_version)
      return [] if time.nil?

      line = lines.at(*base_path, "at")
      [build_step("travel", time, {}, line, "at", invalid, api_version)]
    end

    def setup_steps(resources, lines, invalid, api_version)
      resources.map do |name, (resource, path)|
        line = lines.at(*path)
        # YAML reads some bare words (`on`, `yes`) as booleans.
        unless name.is_a?(String) && Scenarios::REFERENCE.match?("$#{name}")
          invalid.call("`#{name}` is not a valid name: quote it or pick another", line)
        end
        action, args, options = case resource
        when nil then [name, nil, {}]
        when String then [resource, nil, {}]
        when Hash
          options = resource.slice("as", "error", "organization")
          [resource.fetch("type", name), resource.except("type", "as", "error", "organization"), options]
        else [name, resource, {}]
        end
        invalid.call("`#{name}`: a `setup` resource is bound under its name, without `as`", line) if options.key?("as")
        if resource.is_a?(Hash) && resource.key?("at")
          invalid.call("`#{name}`: a `setup` resource takes no `at`: put `at` on the file or the test, " \
            "which moves the clock before the whole setup", line)
        end
        build_step(action, args, options.merge("as" => name), line, "setup #{name} (#{action})", invalid, api_version)
      end
    end

    # The steps of the file or of a test. With `via: graphql` on the file or the test, an action with a
    # GraphQL action runs it, unless the step says `via: rest`.
    def flow_steps(flow, lines, path, invalid, api_version, via: nil, prefix: nil)
      (flow || []).each_with_index.flat_map do |step, index|
        line = lines.at(*path, index)
        label = [prefix, "step #{index + 1}"].compact.join(" ")
        step = {step => nil} if step.is_a?(String)
        invalid.call("#{label} must be a hash or an action name", line) unless step.is_a?(Hash)
        step = with_via(step, via)
        repeated(step, label, line, invalid).map do |each_step, each_label, collect|
          built = flow_step(each_step, each_label, line, invalid, api_version)
          collect ? built.merge("collect" => collect) : built
        end
      end
    end

    def with_via(step, via)
      return step if via.nil? || step.key?("via")
      return step.merge("step" => with_via(step["step"], via)) if step["step"].is_a?(Hash)

      action = (step.keys & Aliases.all.keys).first
      return step unless action && Aliases.all.fetch(action).any? { it.key?("graphql") }

      step.merge("via" => via)
    end

    def flow_step(step, label, line, invalid, api_version)
      # `api_key` is a builder and an option of the REST steps: next to a verb, it is the option.
      actions = step.keys & (ACTIONS + Aliases.all.keys)
      actions -= ALL_OPTIONS if actions.size > 1
      invalid.call("#{label} must have exactly one action: #{step.keys}", line) unless actions.size == 1
      action = actions.first
      label = "#{label} (#{action})"
      CONFLICTING_KEYS.each do |keys, reason|
        invalid.call("#{label}: #{keys.map { "`#{it}`" }.join(" and ")} cannot go together: #{reason}", line) if (keys - step.keys).empty?
      end
      build_step(action, step[action], step.except(action), line, label, invalid, api_version)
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
      when Array then value.map { with_index(it, index) }
      when "$index" then index
      when String then value.gsub(INDEX, index.to_s)
      else value
      end
    end

    def build_step(action, args, options, line, label, invalid, api_version)
      time, options = timed(action, options, line, label, invalid)
      because, options = explained(options, line, label, invalid)
      step = untimed_step(action, args, options, line, label, invalid, api_version)
      step = step.merge("at" => time) if time
      because ? step.merge("because" => because) : step
    end

    # `because:` next to `expect` explains how the expected values come out; a failed `expect` prints it.
    def explained(options, line, label, invalid)
      return [nil, options] unless options.key?("because")

      invalid.call("#{label}: `because` takes a text", line) unless options["because"].is_a?(String)
      invalid.call("#{label}: `because` explains an `expect`: add one", line) unless options.key?("expect")
      [options["because"].strip, options.except("because")]
    end

    # `at: "2026-04-01T01:00:00Z"` (or `@now+1d`) on a step moves the clock there before it runs, as a
    # `travel` step would.
    def timed(action, options, line, label, invalid)
      return [nil, options] unless options.key?("at")

      invalid.call("#{label}: `travel` takes no `at`", line) if action == "travel"
      invalid.call("#{label}: `at` takes a time (`@now+31d` or an iso8601 time)", line) unless options["at"].is_a?(String)
      [options["at"], options.except("at")]
    end

    def untimed_step(action, args, options, line, label, invalid, api_version)
      return alias_step(action, args, options, line, label, invalid, api_version) if Aliases.all.key?(action)

      invalid.call("#{label}: unknown action `#{action}`", line) unless ACTIONS.include?(action)
      allowed = OPTIONS.fetch(option_group(action))
      unknown = options.keys - allowed
      invalid.call("#{label}: `#{action}` does not take #{unknown}", line) if unknown.any?
      name = options.fetch("as") { %w[expect travel perform_billing organization].include?(action) ? nil : action }
      args = builder_args(action, args, name, label, line, invalid)
      {"action" => action, "args" => args, "options" => options.except("as"), "name" => name, "line" => line,
       "label" => label}
    end

    # An action of actions.yml, as the REST or `graphql` step it stands for, bound under its own name.
    def alias_step(action, args, options, line, label, invalid, api_version)
      if options.key?("via") && !Aliases::VIAS.include?(options["via"])
        invalid.call("#{label}: `via` must be one of #{Aliases::VIAS.join(", ")}", line)
      end
      unknown = options.keys - OPTIONS.fetch(Aliases.graphql?(action, options) ? "graphql_alias" : "http_alias")
      invalid.call("#{label}: `#{action}` does not take #{unknown}", line) if unknown.any?
      # Built first with every default param; `with_default_params` builds it again without the unbound ones.
      all_args = Aliases.with_default_params(action, args, options, api_version)
      plain_action, plain_args, plain_options = Aliases.expand(action, all_args, options, api_version:)
      {"action" => plain_action, "args" => plain_args, "options" => plain_options.except("as"),
       "name" => options.fetch("as", action), "line" => line, "label" => label,
       "alias" => {"action" => action, "args" => args, "all_args" => all_args, "options" => options, "api_version" => api_version}}
    rescue ArgumentError => e
      invalid.call("#{label}: #{e.message}", line)
    end

    def option_group(action)
      return "http" if HTTP_VERBS.include?(action)
      return "builder" if API_BUILDERS.key?(action)
      return "factory" if FACTORY_BUILDERS.include?(action)
      return "graphql" if action == "graphql"
      return "events" if %w[webhooks activity_logs].include?(action)
      return "none" if %w[organization perform_billing].include?(action)

      "default"
    end

    def builder_args(action, args, name, label, line, invalid)
      if API_BUILDERS.key?(action) || FACTORY_BUILDERS.include?(action)
        args ||= {}
        invalid.call("#{label}: `#{action}` takes a hash of attributes", line) unless args.is_a?(Hash)
      end
      return API_BUILDERS[action][:defaults].call(name).merge(args) if API_BUILDERS.key?(action)

      args
    end

    def validate_step(step, organization, invalid)
      action = step["action"]
      args = step["args"]
      options = step["options"]
      at = ->(message) { invalid.call("#{step["label"]}: #{message}", step["line"]) }

      case action
      when "graphql"
        at.call("`graphql` takes a query") unless args.is_a?(String)
        validate_permissions(options["permissions"], at) if options.key?("permissions")
      when "value"
        unless args.is_a?(Hash) && args.keys.size == 1 && %w[value text].include?(args.keys.first)
          at.call("`value` takes `value:` or `text:`")
        end
      when "api_key" then validate_api_key(args, at)
      when "membership"
        unknown = args.keys - %w[role]
        at.call("`membership` takes `role`") if unknown.any?
        at.call("a `membership` is also a member of the sandbox: it takes no `organization`") if options.key?("organization")
        at.call("`role` must be one of #{ROLES.join(", ")}") if args.key?("role") && !ROLES.include?(args["role"])
      when "organization"
        unless args.is_a?(Hash) && args.any? && (args.keys - ORGANIZATION_STEP_KEYS).empty?
          at.call("`organization` takes #{ORGANIZATION_STEP_KEYS.join(", ")}")
        end
        validate_organization(args, ->(message, _line = nil) { at.call(message) }) if args.is_a?(Hash)
      when "travel"
        at.call("`travel` takes a time (`@now+31d` or an iso8601 time)") unless args.is_a?(String)
      when "perform_billing"
        at.call("`perform_billing` takes no argument") unless args.nil?
      when "webhooks", "activity_logs" then validate_events(action, args, organization, at)
      when "expect"
        at.call("`expect` takes a hash of `$reference: expected value`") unless args.is_a?(Hash) && args.any?
        args.each_key { |key| at.call("`#{key}` is not a reference") unless REFERENCE.match?(key.to_s) }
        validate_matchers(args, at)
      when *HTTP_VERBS
        at.call("`#{action}` takes a path") unless args.is_a?(String) && !args.empty?
        at.call("`params` takes a hash") if options.key?("params") && !options["params"].is_a?(Hash)
      end
      validate_error(options["error"], at) if options.key?("error")
      validate_matchers(options["expect"], at) if options.key?("expect")
      if options.key?("organization") && !ORGANIZATION_REFERENCES.include?(options["organization"])
        at.call("`organization` takes #{ORGANIZATION_REFERENCES.join(" or ")}")
      end
      validate_times([args, options], at)
    end

    def validate_permissions(permissions, at)
      unknown = permissions.is_a?(Array) ? permissions - Permission::DATA.keys : nil
      at.call("`permissions` takes a list of config/permissions.yml permissions: #{unknown}") unless unknown&.empty?
    end

    def validate_api_key(args, at)
      unknown = args.keys - %w[permissions]
      at.call("`api_key` takes `permissions`") if unknown.any?
      permissions = args.fetch("permissions", {})
      valid = permissions.is_a?(Hash) && (permissions.keys - ApiKey::RESOURCES).empty? &&
        permissions.values.all? { |modes| modes.is_a?(Array) && (modes - ApiKey::MODES).empty? }
      at.call("`permissions` takes `{ resource: [read, write] }` with ApiKey::RESOURCES") unless valid
    end

    def validate_events(action, args, organization, at)
      args ||= {}
      at.call("`#{action}` takes `types`") unless args.is_a?(Hash) && (args.keys - EVENT_KEYS).empty?
      if action == "webhooks" && organization["webhook_endpoint"] == false
        at.call("`webhooks` needs the webhook endpoint of the organization")
      end
      known = (action == "webhooks") ? SendWebhookJob::WEBHOOK_SERVICES.keys : Clickhouse::ActivityLog::ACTIVITY_TYPES.values
      types = args.fetch("types", ["*"])
      at.call("`types` takes a list of patterns") unless types.is_a?(Array) && types.all?(String)
      types.each do |pattern|
        at.call("`#{pattern}` matches no #{action} type") if known.none? { |type| File.fnmatch(pattern, type) }
      end
    end

    def validate_error(error, at)
      valid = error.is_a?(Hash) && error.any? && (error.keys - ERROR_KEYS).empty?
      at.call("`error` takes #{ERROR_KEYS.join(", ")}") unless valid
    end

    def validate_matchers(value, at)
      case value
      when Hash
        tilde_keys = value.keys.grep(/\A~/)
        if tilde_keys.any? && !MATCHERS.include?(value.keys.sort)
          at.call("`#{tilde_keys.first}` must be one of #{MATCHERS.flatten.uniq.join(", ")}, alone in its hash (`~match` goes with `~length`)")
        end
        if value.key?("~length") && !(value["~length"].is_a?(Integer) && value["~length"] >= 0)
          at.call("`~length` takes a number of items, 0 or more")
        end
        if value.keys == ["~format"] && !FORMATS.key?(value["~format"])
          at.call("unknown format `#{value["~format"]}`, one of #{FORMATS.keys.join(", ")}")
        end
        if value.keys == ["~unordered"] && !value["~unordered"].is_a?(Array)
          at.call("`~unordered` takes a list")
        end
        value.each_value { |each_value| validate_matchers(each_value, at) }
      when Array then value.each { |item| validate_matchers(item, at) }
      end
    end

    def validate_times(value, at)
      case value
      when Hash then value.each_value { |each_value| validate_times(each_value, at) }
      when Array then value.each { |item| validate_times(item, at) }
      when String
        at.call("invalid time `#{value}`: `@now`, `@now+10d` or `@now-1h`") if value.start_with?("@") && !TIME.match?(value)
      end
    end

    # Every reference names an organization or a name bound by an earlier step.
    # An action step takes the `default_params` of its action that it leaves out, when their resource is
    # bound before it, and is expanded again with them.
    def with_default_params(steps, bound, invalid)
      steps.map do |step|
        source = step.delete("alias")
        if source
          args = Aliases.with_default_params(source["action"], source["args"], source["options"], source["api_version"], bound)
          step = step.merge(expanded_alias(source, args, step, invalid)) unless args == source["all_args"]
        end
        bound << step["name"] if step["name"]
        bound << step["collect"].first if step["collect"]
        step
      end
    end

    def expanded_alias(source, args, step, invalid)
      plain_action, plain_args, plain_options = Aliases.expand(source["action"], args, source["options"], api_version: source["api_version"])
      {"action" => plain_action, "args" => plain_args, "options" => plain_options.except("as")}
    rescue ArgumentError => e
      invalid.call("#{step["label"]}: #{e.message}", step["line"])
    end

    def validate_references(steps, bound, invalid)
      steps.each do |step|
        at = ->(message) { invalid.call("#{step["label"]}: #{message}", step["line"]) }
        each_reference(step) do |reference|
          name = reference[/\A\$([a-z_][a-z0-9_]*)/, 1]
          at.call("`#{reference}` is not a valid reference") unless name
          at.call("`#{reference}`: no resource or step is bound as `#{name}` before") unless bound.include?(name)
        end
        bound << step["name"] if step["name"]
        bound << step["collect"].first if step["collect"]
      end
    end

    def each_reference(step, &block)
      args = step["args"]
      case step["action"]
      when "graphql" then nil # the query holds GraphQL variables, not references
      when "value"
        args.key?("text") ? args["text"].to_s.scan(PATH_REFERENCE).each(&block) : each_full_reference(args, &block)
      when "expect"
        args.each_key(&block)
        each_full_reference(args.values, &block)
      when *HTTP_VERBS then args.scan(PATH_REFERENCE).each(&block)
      else each_full_reference(args, &block)
      end
      each_full_reference(step["options"], &block)
    end

    def each_full_reference(value, &block)
      case value
      when Hash then value.each_value { |each_value| each_full_reference(each_value, &block) }
      when Array then value.each { |item| each_full_reference(item, &block) }
      when String then yield value if value.start_with?("$")
      end
    end
  end
end
