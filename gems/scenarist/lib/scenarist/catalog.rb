# frozen_string_literal: true

require "cgi"
require "yaml"

module Scenarist
  # Named actions loaded from a YAML file: each entry names an HTTP call or a GraphQL query, and a step
  # that uses the name is expanded at load time into the plain HTTP or `graphql` step it stands for.
  #
  #   - { name: create_order, method: post, path: orders, root: order }
  #   - { name: get_order, method: get, path: "orders/:id" }
  #   - { name: get_order, graphql: "query($id: ID!) { order(id: $id) { status } }" }
  #
  # An HTTP entry takes `name`, `method`, `path`, and optionally `root`, `response_root` and
  # `raw_response`. The arguments of the step become the body, under `root` when it is given, or the
  # query string of a `get` or `delete`. `:name` in the path takes the argument `name`. A GraphQL entry
  # takes `name` and `graphql`: each argument is a variable of the query, or all of them together are
  # the one variable named by `variable`. Any entry takes `default_params`: arguments, each a reference
  # such as `$order.id`, that a step gets when it leaves them out and their resource is bound before it.
  #
  # A name can have one GraphQL entry next to its HTTP entries, and several HTTP entries when the
  # configuration gives a `variant`: the key that tells them apart, its values, and what a step asks for.
  # - `variant: { key:, values:, requested: ->(step, load) {}, default: ->(step, load) {} }`
  # - `interface.(step, load, has_graphql)` answers "graphql", "rest" or nil (HTTP when the name has an
  #   HTTP entry);
  # - `path.(path, entry)` rewrites the path of an entry;
  # - `strip` lists the options that only select an entry, and are removed from the expanded step.
  class Catalog
    HTTP_KEYS = %w[name method path root response_root raw_response default_params].freeze
    GRAPHQL_KEYS = %w[name graphql variable default_params].freeze
    HTTP_VERBS = %w[get post put patch delete].freeze
    # The options of the expanded step that the arguments fill.
    FILLED = %w[body params variables].freeze
    # A default param is a reference to a bound value: `$order.id`.
    DEFAULT_PARAM = /\A\$([a-z_][a-z0-9_]*)(\.[a-z0-9_.]+)?\z/
    # `:name` in a path takes the argument `name` of the step.
    PATH_PARAM = /:([a-z_][a-z0-9_]*)/

    attr_reader :file, :entries

    def initialize(file:, variant: nil, interface: nil, path: nil, strip: [])
      @file = file
      @variant = variant
      @interface = interface || ->(_step, _load, _has_graphql) {}
      @path = path || ->(path, _entry) { path }
      @strip = strip
      @http_keys = variant ? HTTP_KEYS.dup.insert(-2, variant.fetch(:key)) : HTTP_KEYS
    end

    def install(config)
      @entries = load(@file, taken: config.actions.names + config.options.names)
      @entries.each_key do |name|
        config.action name,
          tags: ->(step, load) { graphql?(name, step, load) ? %i[catalog catalog_graphql] : %i[catalog catalog_http] },
          takes: ->(step, load) { target_options(name, step, load) },
          expand: ->(step, load) { expand(name, step, load) },
          call: ->(_context, step) { raise Error, "`#{step.action}` is expanded at load time" }
      end
    end

    # The entries of a file by name. `taken` lists the names an entry cannot have.
    def load(file, taken: [])
      data = YAML.safe_load_file(file) || []
      invalid = ->(message) { raise InvalidScenario, "#{file}: #{message}" }
      invalid.call("the file must hold a list of actions") unless data.is_a?(Array)
      data.each_with_index { |definition, index| validate(definition, index, taken, invalid) }
      entries = data.group_by { |definition| definition["name"] }
      entries.each { |name, definitions| validate_variants(name, definitions, invalid) }
      entries.transform_values(&:freeze).freeze
    end

    # Whether a step runs the GraphQL entry of `name`.
    def graphql?(name, step, load)
      definitions = @entries.fetch(name)
      interface = @interface.call(step, load, definitions.any? { |definition| definition.key?("graphql") })
      interface ? interface == "graphql" : definitions.all? { |definition| definition.key?("graphql") }
    end

    # The entry `name` for a step: its GraphQL entry, or the HTTP entry of the variant the step asks
    # for, else of the default variant, else the only HTTP entry with this name.
    def definition(name, step, load)
      graphql, definitions = @entries.fetch(name).partition { |definition| definition.key?("graphql") }
      if graphql?(name, step, load)
        return graphql.first if graphql.any?

        raise ArgumentError, "`#{name}` has no GraphQL action"
      end
      raise ArgumentError, "`#{name}` has no REST action" if definitions.empty?
      return definitions.first unless @variant

      key = @variant.fetch(:key)
      requested = @variant.fetch(:requested).call(step, load)
      wanted = requested || @variant.fetch(:default).call(step, load)
      found = definitions.find { |definition| definition[key] == wanted }
      found ||= definitions.first if definitions.one? && (requested.nil? || definitions.first[key].nil?)
      return found if found

      raise ArgumentError, "`#{name}` has no action for #{key} #{wanted}"
    end

    # The plain step that the step `name: args` stands for. An ArgumentError names what is wrong.
    def expand(name, step, load)
      definition = definition(name, step, load)
      options = step.options.except(*@strip)
      args = with_default_params(definition, step.args, load.bound)
      args = {} if args.nil?
      raise ArgumentError, "`#{name}` takes a hash of arguments" unless args.is_a?(Hash)
      if definition.key?("graphql")
        return step.with(action: "graphql", args: definition["graphql"],
          options: options.merge("variables" => graphql_variables(definition, args)))
      end

      path, rest = expand_path(name, definition, args)
      key = %w[get delete].include?(definition["method"]) ? "params" : "body"
      payload = definition["root"] ? {definition["root"] => rest} : rest
      options = response_options(definition).merge(options)
      options = options.merge(key => payload) unless key == "params" && rest.empty?
      step.with(action: definition["method"], args: path, options:)
    end

    # How the step reads the response: `raw` keeps the whole body, `response_root` the value under that
    # key. The `raw` option of the step wins over both.
    def response_options(definition)
      return {"raw" => true} if definition["raw_response"]

      root = definition.fetch("response_root", definition["root"])
      root ? {"response_root" => root} : {}
    end

    def graphql_variables(definition, args)
      definition["variable"] ? {definition["variable"] => args} : args
    end

    private

    # A step of an entry takes the options of the step it stands for, except the ones its arguments fill.
    def target_options(name, step, load)
      target = if graphql?(name, step, load)
        "graphql"
      else
        @entries.fetch(name).find { |definition| definition.key?("method") }&.fetch("method")
      end
      action = load.config.actions[target]
      action ? load.config.allowed_options(action, step, load) - FILLED : []
    end

    # The arguments of a step, with each default param it leaves out whose resource is bound before it.
    def with_default_params(definition, args, bound)
      return args unless args.nil? || args.is_a?(Hash)

      added = definition.fetch("default_params", {}).reject do |key, reference|
        args&.key?(key) || !bound.include?(reference[DEFAULT_PARAM, 1])
      end
      added.empty? ? args : (args || {}).merge(added)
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
      [@path.call(path, definition), args.except(*used)]
    end

    def validate(definition, index, taken, invalid)
      invalid.call("action #{index + 1} must be a hash with a `name`") unless definition.is_a?(Hash) && definition["name"].is_a?(String)
      name = definition["name"]
      at = ->(message) { invalid.call("`#{name}`: #{message}") }
      at.call("is already an action or an option") if taken.include?(name)
      validate_default_params(definition, at) if definition.key?("default_params")
      if definition.key?("graphql")
        unknown = definition.keys - GRAPHQL_KEYS
        at.call("a GraphQL action takes #{GRAPHQL_KEYS.join(", ")}, not #{unknown}") if unknown.any?
        at.call("`graphql` takes a query") unless definition["graphql"].is_a?(String)
      else
        unknown = definition.keys - @http_keys
        at.call("a REST action takes #{@http_keys.join(", ")}, not #{unknown}") if unknown.any?
        at.call("`method` must be one of #{HTTP_VERBS.join(", ")}") unless HTTP_VERBS.include?(definition["method"])
        at.call("`path` takes a path") unless definition["path"].is_a?(String) && !definition["path"].empty?
        validate_variant(definition, at)
        validate_response(definition, at)
      end
    end

    def validate_variant(definition, at)
      return unless @variant

      key = @variant.fetch(:key)
      values = @variant.fetch(:values)
      at.call("`#{key}` must be one of #{values.join(", ")}") if definition.key?(key) && !values.include?(definition[key])
    end

    def validate_default_params(definition, at)
      defaults = definition["default_params"]
      return if defaults.is_a?(Hash) && defaults.any? && defaults.values.all? { |value| value.is_a?(String) && DEFAULT_PARAM.match?(value) }

      at.call("`default_params` takes a hash of arguments, each a reference such as `$subscription.external_id`")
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

    # One name holds HTTP entries of different variants, and one GraphQL entry at most.
    def validate_variants(name, definitions, invalid)
      graphql, http = definitions.partition { |definition| definition.key?("graphql") }
      invalid.call("`#{name}` has more than one GraphQL action") if graphql.size > 1
      return if http.size <= 1

      key = @variant&.fetch(:key)
      values = http.map { |definition| key && definition[key] }
      return if values.all? && values.uniq.size == values.size

      invalid.call("`#{name}` has more than one REST action#{": each needs its own `#{key}`" if key}")
    end
  end
end
