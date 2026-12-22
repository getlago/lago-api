# frozen_string_literal: true

module Scenarios
  # The actions of spec/support/scenarios/actions.yml: names for a REST call or
  # a GraphQL query, expanded by the loader into a plain REST or `graphql` step.
  # A name has REST actions, one per API version, and at most one GraphQL action.
  module Aliases
    FILE = File.expand_path("actions.yml", __dir__)
    HTTP_KEYS = %w[name method path root response_root raw_response api_version default_params].freeze
    GRAPHQL_KEYS = %w[name graphql variable default_params].freeze
    # A default param is a reference to a bound value: `$subscription.external_id`.
    DEFAULT_PARAM = /\A\$([a-z_][a-z0-9_]*)(\.[a-z0-9_.]+)?\z/
    # `:name` in a path takes the argument `name` of the step.
    PATH_PARAM = /:([a-z_][a-z0-9_]*)/
    # The `via` option of a step: which action of the name it runs.
    VIAS = %w[rest graphql].freeze

    module_function

    # The actions of actions.yml by name.
    def all
      ALL
    end

    def load(file)
      data = YAML.safe_load_file(file) || []
      invalid = ->(message) { raise InvalidScenario, "#{file}: #{message}" }
      invalid.call("the file must hold a list of actions") unless data.is_a?(Array)
      data.each_with_index { |definition, index| validate(definition, index, invalid) }
      actions = data.group_by { it["name"] }
      actions.each { |name, definitions| validate_versions(name, definitions, invalid) }
      actions.transform_values(&:freeze).freeze
    end

    def validate(definition, index, invalid)
      invalid.call("action #{index + 1} must be a hash with a `name`") unless definition.is_a?(Hash) && definition["name"].is_a?(String)
      name = definition["name"]
      at = ->(message) { invalid.call("`#{name}`: #{message}") }
      at.call("is already an action or an option") if (ACTIONS + ALL_OPTIONS).include?(name)
      validate_default_params(definition, at) if definition.key?("default_params")
      if definition.key?("graphql")
        unknown = definition.keys - GRAPHQL_KEYS
        at.call("a GraphQL action takes #{GRAPHQL_KEYS.join(", ")}, not #{unknown}") if unknown.any?
        at.call("`graphql` takes a query") unless definition["graphql"].is_a?(String)
      else
        unknown = definition.keys - HTTP_KEYS
        at.call("a REST action takes #{HTTP_KEYS.join(", ")}, not #{unknown}") if unknown.any?
        at.call("`method` must be one of #{HTTP_VERBS.join(", ")}") unless HTTP_VERBS.include?(definition["method"])
        at.call("`path` takes a path") unless definition["path"].is_a?(String) && !definition["path"].empty?
        if definition.key?("api_version") && !API_VERSIONS.include?(definition["api_version"])
          at.call("`api_version` must be one of #{API_VERSIONS.join(", ")}")
        end
        validate_response(definition, at)
      end
    end

    def validate_default_params(definition, at)
      defaults = definition["default_params"]
      return if defaults.is_a?(Hash) && defaults.any? && defaults.values.all? { it.is_a?(String) && DEFAULT_PARAM.match?(it) }

      at.call("`default_params` takes a hash of arguments, each a reference such as `$subscription.external_id`")
    end

    # The arguments of a step, with each default param it leaves out whose resource is bound before the
    # step, or every one of them without `bound`.
    def with_default_params(name, args, options, api_version, bound = nil)
      defaults = definition(name, api_version, options).fetch("default_params", {})
      return args unless args.nil? || args.is_a?(Hash)

      added = defaults.reject { |key, reference| args&.key?(key) || (bound && !bound.include?(reference[DEFAULT_PARAM, 1])) }
      added.empty? ? args : (args || {}).merge(added)
    end

    # The response is read under `response_root`, else under `root`, unless `raw_response` keeps it whole.
    def validate_response(definition, at)
      if definition.key?("response_root")
        at.call("`response_root` takes a key") unless definition["response_root"].is_a?(String) && !definition["response_root"].empty?
        at.call("`response_root` is the same as `root`: leave it out") if definition["response_root"] == definition["root"]
        at.call("`response_root` and `raw_response` cannot go together") if definition.key?("raw_response")
      end
      at.call("`raw_response` takes true") if definition.key?("raw_response") && definition["raw_response"] != true
    end

    # One name holds REST actions of different API versions, and one GraphQL action at most.
    def validate_versions(name, definitions, invalid)
      graphql, http = definitions.partition { it.key?("graphql") }
      invalid.call("`#{name}` has more than one GraphQL action") if graphql.size > 1
      return if http.size <= 1

      versions = http.map { it["api_version"] }
      return if versions.all? && versions.uniq.size == versions.size

      invalid.call("`#{name}` has more than one REST action: each needs its own `api_version`")
    end

    # Whether a step runs the GraphQL action of `name`: with `via: graphql`,
    # or when the name has no REST action.
    def graphql?(name, options = {})
      return options["via"] == "graphql" if options.key?("via")

      all.fetch(name).all? { it.key?("graphql") }
    end

    # The action `name` for a step: its GraphQL action with `via: graphql`;
    # else the REST action of `requested` (the `api_version` of the step) or
    # of the scenario, else the only REST action with this name.
    def definition(name, api_version, options)
      graphql, definitions = all.fetch(name).partition { it.key?("graphql") }
      if graphql?(name, options)
        return graphql.first if graphql.any?

        raise ArgumentError, "`#{name}` has no GraphQL action"
      end
      raise ArgumentError, "`#{name}` has no REST action" if definitions.empty?

      requested = options["api_version"]
      wanted = requested || api_version
      found = definitions.find { it["api_version"] == wanted }
      found ||= definitions.first if definitions.one? && (requested.nil? || definitions.first["api_version"].nil?)
      return found if found

      raise ArgumentError, "`#{name}` has no action for api_version #{wanted}"
    end

    # The plain action, its argument and its options for the step `name: args`.
    # An error names what is wrong; the caller adds the line.
    def expand(name, args, options, api_version:)
      definition = definition(name, api_version, options)
      options = options.except("api_version", "via")
      args = args.nil? ? {} : args
      raise ArgumentError, "`#{name}` takes a hash of arguments" unless args.is_a?(Hash)
      return ["graphql", definition["graphql"], options.merge("variables" => graphql_variables(definition, args))] \
        if definition.key?("graphql")

      path, rest = expand_path(name, definition, args)
      key = %w[get delete].include?(definition["method"]) ? "params" : "body"
      payload = definition["root"] ? {definition["root"] => rest} : rest
      options = response_options(definition).merge(options)
      options = options.merge(key => payload) unless key == "params" && rest.empty?
      [definition["method"], path, options]
    end

    # How the step reads the response: `raw` keeps the whole body, `response_root` the value under that key.
    # The `raw` option of the step wins over both.
    def response_options(definition)
      return {"raw" => true} if definition["raw_response"]

      root = definition.fetch("response_root", definition["root"])
      root ? {"response_root" => root} : {}
    end

    def graphql_variables(definition, args)
      definition["variable"] ? {definition["variable"] => args} : args
    end

    def expand_path(name, definition, args)
      used = []
      path = definition["path"].gsub(PATH_PARAM) do
        param = Regexp.last_match(1)
        raise ArgumentError, "`#{name}` needs `#{param}` for its path" unless args.key?(param)

        used << param
        value = args[param].to_s
        value.start_with?("$") ? value : CGI.escapeURIComponent(value)
      end
      [versioned(path, definition["api_version"]), args.except(*used)]
    end

    # A path under /api/ is kept; any other is relative to `api_version`, or
    # to the api_version of the scenario when the action gives none.
    def versioned(path, api_version)
      return path if path.start_with?("/api/")

      path = path.delete_prefix("/")
      api_version ? "/api/v#{api_version}/#{path}" : path
    end

    ALL = load(FILE)
  end
end
