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

    def load(file)
      data = YAML.safe_load_file(file, aliases: true)
      invalid = ->(message, line = 1) { raise InvalidScenario, "#{file}:#{line}: #{message}" }
      invalid.call("the file must start with a comment: what it checks and the code that decides it") \
        unless File.foreach(file).first.to_s.start_with?("#")
      invalid.call("the file must hold a hash") unless data.is_a?(Hash)
      validate_top_level(data, invalid)

      lines = Lines.parse(file)
      api_version = data.fetch("api_version", 1)
      steps = given_steps(data, lines, invalid, api_version) + flow_steps(data, lines, invalid, api_version)
      organization = data.fetch("organization", nil) || {}
      steps.each { |step| validate_step(step, organization, invalid) }
      validate_references(steps, organization.key?("sandbox") ? %w[organization sandbox] : %w[organization], invalid)

      Scenario.new(
        file:,
        description: data.fetch("description"),
        tags: Array(data["tags"]).map(&:to_sym),
        organization:,
        api_version:,
        steps:,
        given_size: data.fetch("given", nil)&.size || 0,
        pins: data["pins"],
        canary: data["canary"],
        activity_logs: steps.any? { |step| step["action"] == "activity_logs" }
      )
    end

    def validate_top_level(data, invalid)
      unknown = data.keys - TOP_LEVEL_KEYS
      invalid.call("unknown keys #{unknown}") if unknown.any?
      invalid.call("`kind` must be one of #{KINDS.join(", ")}") unless KINDS.include?(data["kind"])
      invalid.call("`description` is required") unless data["description"].is_a?(String)
      invalid.call("`tags` takes a list of names") unless Array(data["tags"]).all?(String)
      if data.key?("api_version") && !API_VERSIONS.include?(data["api_version"])
        invalid.call("`api_version` must be one of #{API_VERSIONS.join(", ")}")
      end
      invalid.call("`given` takes a hash of named resources") unless data.fetch("given", nil).nil? || data["given"].is_a?(Hash)
      invalid.call("`steps` takes a list") unless data.fetch("steps", nil).nil? || data["steps"].is_a?(Array)
      validate_organization(data.fetch("organization", nil) || {}, invalid)
      Rules.check(data, invalid)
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

    # The `given` resources, as steps bound under their name.
    def given_steps(data, lines, invalid, api_version)
      (data.fetch("given", nil) || {}).map do |name, resource|
        line = lines.at("given", name)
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
        invalid.call("`#{name}`: a `given` resource is bound under its name, without `as`", line) if options.key?("as")
        build_step(action, args, options.merge("as" => name), line, "given #{name} (#{action})", invalid, api_version)
      end
    end

    def flow_steps(data, lines, invalid, api_version)
      (data.fetch("steps", nil) || []).each_with_index.flat_map do |step, index|
        line = lines.at("steps", index)
        label = "step #{index + 1}"
        step = {step => nil} if step.is_a?(String)
        invalid.call("#{label} must be a hash or an action name", line) unless step.is_a?(Hash)
        repeated(step, label, line, invalid).map do |each_step, each_label, collect|
          built = flow_step(each_step, each_label, line, invalid, api_version)
          collect ? built.merge("collect" => collect) : built
        end
      end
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
      return alias_step(action, args, options, line, label, invalid, api_version) if Aliases.all.key?(action)

      invalid.call("#{label}: unknown action `#{action}`", line) unless ACTIONS.include?(action)
      allowed = OPTIONS.fetch(option_group(action))
      unknown = options.keys - allowed
      invalid.call("#{label}: `#{action}` does not take #{unknown}", line) if unknown.any?
      name = options.fetch("as") { %w[expect travel organization].include?(action) ? nil : action }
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
      plain_action, plain_args, plain_options = Aliases.expand(action, args, options, api_version:)
      {"action" => plain_action, "args" => plain_args, "options" => plain_options.except("as"),
       "name" => options.fetch("as", action), "line" => line, "label" => label}
    rescue ArgumentError => e
      invalid.call("#{label}: #{e.message}", line)
    end

    def option_group(action)
      return "http" if HTTP_VERBS.include?(action)
      return "builder" if API_BUILDERS.key?(action)
      return "factory" if FACTORY_BUILDERS.include?(action)
      return "graphql" if action == "graphql"
      return "events" if %w[webhooks activity_logs].include?(action)
      return "none" if action == "organization"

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
        if tilde_keys.any? && !MATCHERS.include?(value.keys)
          at.call("`#{tilde_keys.first}` must be one of #{MATCHERS.flatten.join(", ")}, alone in its hash")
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
    def validate_references(steps, organizations, invalid)
      bound = Set.new(organizations)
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
