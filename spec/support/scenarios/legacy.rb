# frozen_string_literal: true

# Temporary: the extensions of the scenario runner that do not have their own file yet.
# The library code among them is plain Ruby, and several files are joined here.
# rubocop:disable Rails, Lint/DuplicateRequire

require "cgi"
require "json"

module Scenarist
  # HTTP steps: `get`, `post`, `put`, `patch` and `delete` take a path, and the options `body`, `params`
  # and `raw`. A reference inside the path is replaced by its value, escaped.
  #
  #   - post: orders
  #     body: { order: { code: $plan.code } }
  #     expect: { status: open }
  #
  # What is specific to an application is given to the extension:
  # - `transport.call(context, request)` sends a Request and gives a Response (Http::Rack,
  #   Http::RailsSession, Http::NetHttp);
  # - `authenticate.(request, context, step)` adds what identifies the caller;
  # - `base_path` (a text, or a lambda of `(context, step)`) goes before a path that does not start with `/`;
  # - `unwrap.(body, context:, step:, request:)` gives the result of the step from the parsed body
  #   (Http::Envelope by default);
  # - `error.(response, body)` gives the shape of an error for the `error` option.
  # A step without `error` whose response is 400 or more fails.
  class Http
    VERBS = %w[get post put patch delete].freeze
    HEADERS = {"Content-Type" => "application/json", "Accept" => "application/json"}.freeze

    Request = Struct.new(:verb, :path, :headers, :body, keyword_init: true) do
      def to_s
        "#{verb.upcase} #{path}"
      end
    end
    Response = Struct.new(:status, :headers, :body, keyword_init: true) do
      def json?
        headers.any? { |name, value| name.to_s.casecmp?("content-type") && value.to_s.include?("json") }
      end
    end

    # Reads the result of a step in a parsed body: the value under the `response_root` of the step; without
    # one, the body without its single key (the keys of `ignore` do not count), unless `raw` keeps it whole.
    class Envelope
      def initialize(single_key: true, ignore: [])
        @single_key = single_key
        @ignore = ignore
      end

      def call(body, context:, step:, request:)
        raw = step.options["raw"]
        root = step.options["response_root"] unless raw
        return rooted(body, raw) unless root
        return body.fetch(root) if body.is_a?(Hash) && body.key?(root)

        context.abort("#{request} answered without `#{root}`: #{body.to_json}")
      end

      private

      def rooted(body, raw)
        return body if raw || !@single_key || !body.is_a?(Hash)

        rest = body.except(*@ignore)
        (rest.size == 1) ? rest.values.first : body
      end
    end

    STATUS_ERROR = ->(response, _body) { {"status" => response.status} }

    def initialize(transport:, authenticate: nil, base_path: nil, unwrap: Envelope.new, error: STATUS_ERROR, headers: HEADERS)
      @transport = transport
      @authenticate = authenticate
      @base_path = base_path
      @unwrap = unwrap
      @error = error
      @headers = headers
    end

    def install(config)
      VERBS.each do |verb|
        config.action verb,
          tags: [:http],
          takes: %w[error expect body params raw],
          references: :path,
          validate: lambda { |step, at, _load|
            at.call("`#{verb}` takes a path") unless step.args.is_a?(String) && !step.args.empty?
            at.call("`params` takes a hash") if step.options.key?("params") && !step.options["params"].is_a?(Hash)
          },
          call: ->(context, step) { call(context, step) }
      end
      config.option "body"
      config.option "params"
      config.option "raw", shared: true
      config.conflict %w[error raw], "`raw` has no effect on an error"
      config.conflict %w[get body], "a GET sends no body: use `params`"
    end

    # Sends the request of a step. The hooks of `:request` run around it, with the request.
    def call(context, step)
      request = request(context, step)
      response = context.around(:request, request) { @transport.call(context, request) }
      body = parsed(response)
      return context.error(@error.call(response, body), message: "#{request} answered #{response.status}: #{response.body}") if context.expects_error?(step)

      context.abort("#{request} answered #{response.status}: #{response.body}") if response.status >= 400
      @unwrap.call(body, context:, step:, request: request.to_s)
    end

    # A query string with nested keys: `{ a: { b: [1, 2] } }` is `a[b][]=1&a[b][]=2`.
    def self.query(params, prefix = nil)
      case params
      when Hash
        params.sort_by { |key, _| key.to_s }.map { |key, value| query(value, prefix ? "#{prefix}[#{key}]" : key.to_s) }.reject(&:empty?).join("&")
      when Array then params.map { |value| query(value, "#{prefix}[]") }.join("&")
      else "#{CGI.escape(prefix.to_s)}=#{CGI.escape(params.to_s)}"
      end
    end

    private

    def request(context, step)
      options = step.options
      path = context.interpolate(step.args) { |value| CGI.escapeURIComponent(value) }
      path = "#{base_path(context, step)}#{path}" unless path.start_with?("/")
      # A query string written in the path is kept, and `params` are added to it.
      params = options["params"]
      path = "#{path}#{path.include?("?") ? "&" : "?"}#{self.class.query(params)}" if params.is_a?(Hash) && params.any?
      body = options["body"]
      request = Request.new(verb: step.action, path:, headers: @headers.dup,
        body: (step.action == "get" || body.nil?) ? nil : body.to_json)
      @authenticate&.call(request, context, step)
      request
    end

    def base_path(context, step)
      @base_path.respond_to?(:call) ? @base_path.call(context, step) : @base_path
    end

    def parsed(response)
      return response.body unless response.json?
      return {} if response.body.to_s.strip.empty?

      JSON.parse(response.body)
    end
  end
end

module Scenarist
  class Http
    # Sends the requests through the integration session of the running example, as a Rails request spec does.
    class RailsSession
      def call(context, request)
        context.host.process(request.verb.to_sym, request.path, params: request.body, headers: request.headers)
        response = context.host.response
        Response.new(status: response.status, headers: {"Content-Type" => response.media_type.to_s}, body: response.body)
      end
    end
  end
end

module Scenarist
  # GraphQL steps: `graphql` takes a query, and the options `variables` and `raw`.
  #
  #   - graphql: "query($id: ID!) { order(id: $id) { status } }"
  #     variables: { id: $order.id }
  #     expect: { status: open }
  #
  # `executor.call(context, step, query:, variables:)` runs the query and gives the response as a hash
  # with `data` and `errors` (GraphQL::HttpEndpoint, GraphQL::InProcess). The step gives the value of the
  # queried field when the query has one, else `data`; `raw` keeps the whole response.
  # `error.(errors)` gives the shape of an error for the `error` option: by default the `status`, `code`
  # and `details` of the `extensions` of the first error.
  class GraphQL
    EXTENSIONS_ERROR = ->(errors) { (errors&.first&.fetch("extensions", {}) || {}).slice("status", "code", "details") }

    def initialize(executor:, error: EXTENSIONS_ERROR)
      @executor = executor
      @error = error
    end

    def install(config)
      config.action "graphql",
        tags: [:graphql],
        takes: %w[error expect variables raw],
        references: :none,
        validate: ->(step, at, _load) { at.call("`graphql` takes a query") unless step.args.is_a?(String) },
        call: ->(context, step) { call(context, step) }
      config.option "variables"
      config.option "raw", shared: true
      config.conflict %w[error raw], "`raw` has no effect on an error"
    end

    def call(context, step)
      result = @executor.call(context, step, query: step.args, variables: step.options.fetch("variables", {})).to_h
      errors = result["errors"]
      message = "GraphQL answered errors: #{errors.to_json}"
      return context.error(@error.call(errors), message:) if context.expects_error?(step)

      context.abort(message) unless errors.nil? || errors.empty?
      return result if step.options["raw"]

      data = result.fetch("data")
      (data.size == 1) ? data.values.first : data
    end
  end
end

module Scenarist
  # Background jobs: after the action of each step, and before its result is bound and compared, the
  # jobs it enqueued run, and the jobs they enqueue. `drain.call(context)` runs them (Jobs::ActiveJob).
  class Jobs
    def initialize(drain:)
      @drain = drain
    end

    def install(config)
      config.after_action { |context, _step, _outcome| @drain.call(context) }
    end
  end
end

require "time"

module Scenarist
  # Time: the `travel` step moves the clock, `at` on a step moves it before the step runs, and `at` on
  # the file or a test moves it before the setup. A value `@now`, `@now+10d` or `@now-1h` is the time of
  # the clock when its step runs, in iso8601.
  #
  # `clock` moves the clock the application reads: `travel(context, time)`, `now(context)` and
  # `reset(context)`, which runs after each scenario (TimeTravel::ActiveSupportClock).
  class TimeTravel
    TIME = /\A@now(?:(?<sign>[+-])(?<count>\d+)(?<unit>[smhd]))?\z/
    UNITS = {"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}.freeze
    TAKES_A_TIME = "takes a time (`@now+31d` or an iso8601 time)"

    def initialize(clock:)
      @clock = clock
    end

    def install(config)
      config.action "travel",
        binds: :explicit,
        validate: ->(step, at, _load) { at.call("`travel` #{TAKES_A_TIME}") unless step.args.is_a?(String) },
        call: lambda { |context, step|
          travel(context, step.args)
          nil
        }
      config.option "at",
        on: :all,
        resolve: false,
        in_setup: "a `setup` resource takes no `at`: put `at` on the file or the test, which moves the clock before the whole setup",
        validate: lambda { |step, time, at, _load|
          at.call("`travel` takes no `at`") if step.action == "travel"
          at.call("`at` #{TAKES_A_TIME}") unless time.is_a?(String)
          validate_time(time, at)
        },
        before: ->(context, _step, time) { travel(context, context.resolve(time)) }
      config.key "at", prelude: ->(time) { [{action: "travel", args: time, label: "at"}] }
      config.resolver "@", validate: method(:validate_time), resolve: method(:resolve)
      config.after_scenario { |context| @clock.reset(context) }
    end

    private

    def travel(context, time)
      @clock.travel(context, Time.iso8601(time))
    end

    def validate_time(value, at)
      at.call("invalid time `#{value}`: `@now`, `@now+10d` or `@now-1h`") if value.start_with?("@") && !TIME.match?(value)
    end

    def resolve(value, context)
      match = TIME.match(value)
      offset = match[:count] ? Integer(match[:count]) * UNITS.fetch(match[:unit]) : 0
      (@clock.now(context).utc + ((match[:sign] == "-") ? -offset : offset)).iso8601
    end
  end
end

require "active_support"
require "active_support/testing/time_helpers"

module Scenarist
  class TimeTravel
    # Moves `Time.now`, `Date.today` and `DateTime.now` with the stubs of the ActiveSupport time helpers,
    # and lets the clock run from the time it moved to, unlike `travel_to`. It uses the time helpers of
    # the running example when it has them, so that the example and the scenario share one clock.
    class ActiveSupportClock
      class Helpers
        include ActiveSupport::Testing::TimeHelpers
      end

      def travel(context, time)
        helpers = helpers(context)
        offset = time.to_f - Process.clock_gettime(Process::CLOCK_REALTIME, :float_second)
        helpers.travel_back
        stubs = helpers.__send__(:simple_stubs)
        stubs.stub_object(Time, :now) { at(Process.clock_gettime(Process::CLOCK_REALTIME, :float_second) + offset) }
        stubs.stub_object(Date, :today) { Time.now.getlocal.to_date }
        stubs.stub_object(DateTime, :now) { Time.now.getlocal.to_datetime }
      end

      def now(_context)
        Time.now
      end

      def reset(context)
        helpers(context).travel_back
      end

      private

      def helpers(context)
        return context.host if context.host.respond_to?(:travel_back)

        context.state(self)[:helpers] ||= Helpers.new
      end
    end
  end
end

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

require "json"

module Scenarist
  class RecordedCalls
    # Records the JSON bodies the application posts to a URL, with a WebMock stub of the running example.
    module WebMock
      def self.capture(context, recorder, url)
        context.host.stub_request(:post, url).to_return do |request|
          recorder.record(context, JSON.parse(request.body))
          {status: 200, body: ""}
        end
      end
    end
  end
end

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

module Scenarist
  # Setup builders: actions that create a resource from a hash of attributes, over defaults computed
  # from the name the resource is bound under.
  #
  #   setup:
  #     acme: { type: customer, currency: EUR }
  #
  # - `api`: builders that call the API. `{ "customer" => { path:, root:, defaults: ->(name) {} } }`
  #   expands into a `post` step (or `verb:`) whose body holds the attributes under `root`, and whose
  #   result is the value under `root` of the response. They need the HTTP steps.
  # - `factories`: builders for what no endpoint creates. `{ "account" => { factory: :account } }` calls
  #   `create.(context, factory, attributes)`, FactoryBot by default.
  class Builders
    FACTORY_BOT = ->(_context, factory, attributes) { ::FactoryBot.create(factory, **attributes.transform_keys(&:to_sym)) }

    def initialize(api: {}, factories: {}, create: FACTORY_BOT)
      @api = api
      @factories = factories
      @create = create
    end

    def install(config)
      @api.each do |name, builder|
        config.builder name,
          tags: [:api_builder],
          takes: %w[error],
          defaults: builder[:defaults],
          expand: ->(step, _load) { expand(step, builder) },
          call: ->(_context, step) { raise Error, "`#{step.action}` is expanded at load time" }
      end
      @factories.each do |name, builder|
        config.builder name,
          tags: [:factory_builder],
          defaults: builder[:defaults],
          call: ->(context, step) { @create.call(context, builder.fetch(:factory, name.to_sym), step.args) }
      end
    end

    private

    def expand(step, builder)
      root = builder[:root]
      options = step.options.merge("body" => root ? {root => step.args} : step.args)
      options = options.merge("response_root" => root) if root
      step.with(action: builder.fetch(:verb, "post"), args: builder.fetch(:path), options:)
    end
  end
end

module Scenarist
  # An ActiveRecord record bound by a step reads as its attributes: `$account.id`, or a record compared
  # with an expected hash.
  class ActiveRecordValues
    def install(config)
      config.normalize(::ActiveRecord::Base, &:attributes)
    end
  end
end

module Scenarios
  # ENV as a scenario sets it, over the ENV of the process.
  module Env
    # The ENV of the process, before a scenario stubs it.
    BEFORE = ENV

    module_function

    def merge(context, variables)
      stub(context) { |env| env.merge!(variables) }
    end

    def remove(context, names)
      stub(context) { |env| env.except!(*names) }
    end

    def stub(context)
      env = (context.state(self)[:env] ||= {})
      yield env
      context.host.stub_const("ENV", BEFORE.to_h.merge(env))
    end
  end
end

module Scenarios
  # The organization a scenario runs in, bound as `$organization`, and its sandbox as `$sandbox`:
  # - the `organization` key of the file or of a test (feature flags, premium, integrations, self-serve);
  # - the `organization` step, which changes it in the middle of a scenario;
  # - the `organization` option, which runs a request in `$organization` or `$sandbox`.
  class Organizations
    KEYS = %w[feature_flags premium premium_integrations webhook_endpoint self_serve sandbox].freeze
    SANDBOX_KEYS = %w[feature_flags premium_integrations].freeze
    # The organization keys an `organization` step can change.
    STEP_KEYS = %w[feature_flags premium_integrations self_serve].freeze
    # The organizations a request can run in.
    REFERENCES = %w[$organization $sandbox].freeze
    # ENV of the shared context "with self-serve enabled".
    SELF_SERVE_ENV = {"LAGO_SELF_SERVE_ENABLED" => "true", "LAGO_SELF_SERVE_REQUIRE_PAYMENT_METHOD" => "false"}.freeze

    def install(config)
      config.key "organization",
        merge: :merge,
        default: {},
        validate: ->(organization, at) { validate(organization || {}, at) },
        binds: ->(organization) { organization.key?("sandbox") ? %w[organization sandbox] : %w[organization] },
        metadata: ->(organization) { organization["premium"] ? {premium: true} : {} }
      config.action "organization",
        binds: false,
        validate: lambda { |step, at, _load|
          args = step.args
          at.call("`organization` takes #{STEP_KEYS.join(", ")}") unless args.is_a?(Hash) && args.any? && (args.keys - STEP_KEYS).empty?
          validate(args, at) if args.is_a?(Hash)
        },
        call: ->(context, step) { change(context, step.args) }
      config.option "organization",
        on: %i[http graphql catalog builder],
        in_setup: true,
        validate: lambda { |_step, organization, at, _load|
          at.call("`organization` takes #{REFERENCES.join(" or ")}") unless REFERENCES.include?(organization)
        }
      config.before_scenario { |context| create(context) }
    end

    private

    def validate(organization, at)
      at.call("`organization` takes a hash") unless organization.is_a?(Hash)
      unknown = organization.keys - KEYS
      at.call("unknown `organization` keys #{unknown}") if unknown.any?
      flags = organization.fetch("feature_flags", [])
      unless flags.is_a?(Array) && (flags - FeatureFlag::DEFINITION.keys).empty?
        at.call("`feature_flags` takes a list of #{FeatureFlag::DEFINITION.keys.join(", ")}")
      end
      integrations = organization.fetch("premium_integrations", [])
      unless integrations.is_a?(Array) && (integrations - Organization::PREMIUM_INTEGRATIONS).empty?
        at.call("`premium_integrations` takes a list of Organization::PREMIUM_INTEGRATIONS")
      end
      sandbox = organization.fetch("sandbox", {})
      unless sandbox.is_a?(Hash) && (sandbox.keys - SANDBOX_KEYS).empty?
        at.call("`sandbox` takes #{SANDBOX_KEYS.join(", ")}")
      end
      sandbox_flags = sandbox.fetch("feature_flags", [])
      unless sandbox_flags.is_a?(Array) && (sandbox_flags - FeatureFlag::DEFINITION.keys).empty?
        at.call("the `feature_flags` of `sandbox` take a list of #{FeatureFlag::DEFINITION.keys.join(", ")}")
      end
      sandbox_integrations = sandbox.fetch("premium_integrations", [])
      unless sandbox_integrations.is_a?(Array) && (sandbox_integrations - Organization::PREMIUM_INTEGRATIONS).empty?
        at.call("the `premium_integrations` of `sandbox` take a list of Organization::PREMIUM_INTEGRATIONS")
      end
      %w[premium webhook_endpoint self_serve].each do |key|
        at.call("`#{key}` takes true or false") if organization.key?(key) && ![true, false].include?(organization[key])
      end
    end

    def create(context)
      settings = context.scenario.key("organization")
      Env.merge(context, SELF_SERVE_ENV) if settings["self_serve"]
      organization = context.host.create(
        :organization,
        webhook_url: nil,
        feature_flags: settings.fetch("feature_flags", []),
        premium_integrations: settings.fetch("premium_integrations", [])
      )
      context.bind("organization", organization)
      create_sandbox(context, organization, settings["sandbox"]) if settings.key?("sandbox")
    end

    # The sandbox of the organization, bound as `$sandbox`. Its webhooks and
    # activity logs are not read.
    def create_sandbox(context, organization, settings)
      context.bind("sandbox", context.host.create(
        :organization, :sandbox,
        production_organization: organization,
        self_serve: organization.self_serve,
        webhook_url: nil,
        feature_flags: settings.fetch("feature_flags", []),
        premium_integrations: settings.fetch("premium_integrations", [])
      ))
    end

    # Changes the organization in the middle of a scenario: each key given
    # replaces the value of the `organization` of the file. Binds nothing.
    def change(context, settings)
      attributes = settings.slice("feature_flags", "premium_integrations")
      context.bindings["organization"].update!(attributes) if attributes.any?
      if settings.key?("self_serve")
        Env.remove(context, SELF_SERVE_ENV.keys)
        Env.merge(context, SELF_SERVE_ENV) if settings["self_serve"]
      end
      nil
    end
  end
end

module Scenarios
  # API keys: a REST request carries the key created with its organization, or the one its `api_key`
  # option names. The `api_key` builder creates one more key, with its own permissions.
  class ApiKeys
    # The `status`, `code` and `details` of a REST error.
    ERROR = lambda { |response, body|
      body = {} unless body.is_a?(Hash)
      {"status" => response.status, "code" => body["code"], "details" => body["error_details"] || body["details"]}
    }

    def install(config)
      config.builder "api_key",
        validate: lambda { |step, at, _load|
          args = step.args
          at.call("`api_key` takes `permissions`") if (args.keys - %w[permissions]).any?
          permissions = args.fetch("permissions", {})
          valid = permissions.is_a?(Hash) && (permissions.keys - ApiKey::RESOURCES).empty? &&
            permissions.values.all? { |modes| modes.is_a?(Array) && (modes - ApiKey::MODES).empty? }
          at.call("`permissions` takes `{ resource: [read, write] }` with ApiKey::RESOURCES") unless valid
        },
        call: ->(context, step) { create(context, step) }
      config.option "api_key", on: %i[http catalog_http]
    end

    # The authentication of the HTTP steps.
    def authenticate(request, context, step)
      key = step.options["api_key"] || default_key(context, step.options.fetch("organization") { context.bindings["organization"] })
      request.headers["Authorization"] = "Bearer #{key.value}"
    end

    private

    def create(context, step)
      organization = step.options.fetch("organization") { context.bindings["organization"] }
      api_key = context.host.create(:api_key, organization:, name: step.name,
        permissions: step.args.fetch("permissions", ApiKey.default_permissions))
      (context.state(self)[:ids] ||= []) << api_key.id
      api_key
    end

    # The key created with the organization: the keys a scenario adds in `setup` are used only when a step names them.
    def default_key(context, organization)
      organization.api_keys.where.not(id: context.state(self)[:ids] || []).order(:created_at, :id).first
    end
  end
end

module Scenarios
  # The interface a step runs through: `api_version` (REST v1 or v2) and `via` (REST or GraphQL), on the
  # file, on a test or on a step that uses an action of actions.yml.
  class Interfaces
    API_VERSIONS = [1, 2].freeze
    # The `via` option of a step: which action of the name it runs.
    VIAS = %w[rest graphql].freeze

    def install(config)
      config.key "api_version",
        default: 1,
        validate: ->(version, at) { at.call("`api_version` must be one of #{API_VERSIONS.join(", ")}") unless API_VERSIONS.include?(version) }
      config.key "via", validate: ->(via, at) { validate_via(via, at) }
      config.option "api_version", on: [:catalog_http]
      config.option "via", on: [:catalog], validate: ->(_step, via, at, _load) { validate_via(via, at) }
    end

    # A path that does not start with `/` is relative to the api_version of the scenario.
    def base_path(context, _step)
      "/api/v#{context.scenario.key("api_version")}/"
    end

    # How actions.yml picks the action of a name: a step runs the REST action of its `api_version`, else
    # of the scenario, and the GraphQL one with `via: graphql`. With `via: graphql` on the file or the
    # test, an action with a GraphQL action runs it, unless the step says `via: rest`.
    def catalog_settings
      {
        variant: {
          key: "api_version",
          values: API_VERSIONS,
          requested: ->(step, _load) { step.options["api_version"] },
          default: ->(_step, load) { load.key("api_version") }
        },
        interface: ->(step, load, has_graphql) { step.options.fetch("via") { load.key("via") if has_graphql } },
        path: method(:versioned),
        strip: %w[api_version via]
      }
    end

    private

    def validate_via(via, at)
      at.call("`via` must be one of #{VIAS.join(", ")}") unless VIAS.include?(via)
    end

    # A path under /api/ is kept; any other is relative to `api_version`, or
    # to the api_version of the scenario when the action gives none.
    def versioned(path, entry)
      return path if path.start_with?("/api/")

      path = path.delete_prefix("/")
      entry["api_version"] ? "/api/v#{entry["api_version"]}/#{path}" : path
    end
  end
end

module Scenarios
  # Runs GraphQL queries for a scenario: GraphQLHelper defines `controller`,
  # which a request spec already has.
  class GraphQLClient
    include GraphQLHelper
  end

  # Members: the `membership` builder creates a member with a role, and a GraphQL step runs in the
  # process as its `user` (an admin by default), with the permissions of the role or its `permissions`.
  # It is also the executor of the GraphQL steps.
  class Members
    ROLES = %w[admin manager finance].freeze

    def install(config)
      config.builder "membership",
        validate: lambda { |step, at, _load|
          at.call("`membership` takes `role`") if (step.args.keys - %w[role]).any?
          at.call("a `membership` is also a member of the sandbox: it takes no `organization`") if step.options.key?("organization")
          at.call("`role` must be one of #{ROLES.join(", ")}") if step.args.key?("role") && !ROLES.include?(step.args["role"])
        },
        call: ->(context, step) { create(context, step.args) }
      config.option "user", on: %i[graphql catalog_graphql]
      config.option "permissions",
        on: %i[graphql catalog_graphql],
        validate: lambda { |_step, permissions, at, _load|
          unknown = permissions.is_a?(Array) ? permissions - Permission::DATA.keys : nil
          at.call("`permissions` takes a list of config/permissions.yml permissions: #{unknown}") unless unknown&.empty?
        }
    end

    # The executor of the GraphQL steps: the query runs in the process, as a member of the organization.
    def call(context, step, query:, variables:)
      options = step.options
      membership = options["user"] || default_admin(context)
      organization = options.fetch("organization") { context.bindings["organization"] }
      role = roles(context).fetch(membership.id)
      membership = membership.user.memberships.find_by!(organization:) unless membership.organization == organization
      GraphQLClient.new.execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        current_membership: membership,
        permissions: options.fetch("permissions") { Permission.permissions_hash(role) },
        query:,
        variables:
      ).to_h
    end

    private

    # A member of the organization, and of its sandbox when it has one, with the same role.
    def create(context, args)
      role = args.fetch("role", "admin")
      membership = context.host.create(:membership, organization: context.bindings["organization"], role: predefined_role(context, role))
      if (sandbox = context.bindings["sandbox"])
        context.host.create(:membership, organization: sandbox, user: membership.user, role: predefined_role(context, role))
      end
      roles(context)[membership.id] = role
      membership
    end

    # The admin member that runs the GraphQL steps without `user`.
    def default_admin(context)
      context.state(self)[:admin] ||= create(context, {})
    end

    def roles(context)
      context.state(self)[:roles] ||= {}
    end

    def predefined_role(context, code)
      Role.find_by(code:, organization_id: nil) || context.host.create(:role, code.to_sym)
    end
  end
end

module Scenarios
  # `perform_billing` runs the billing clocks at the current time of the example (ScenariosHelper#perform_billing).
  class Billing
    def install(config)
      config.action "perform_billing",
        binds: false,
        validate: ->(step, at, _load) { at.call("`perform_billing` takes no argument") unless step.args.nil? },
        call: lambda { |context, _step|
          context.host.perform_billing
          nil
        }
    end
  end
end

module Scenarios
  # The `webhooks` step: the bodies the app posts to the endpoint of the organization, in order. The
  # endpoint is created with the organization, unless its `webhook_endpoint` is false.
  class Webhooks
    # The endpoint of the organization: the runner records what the app posts to it.
    URL = "https://webhooks.scenarios.test/lago"

    def install(config)
      config.use Scenarist::RecordedCalls.new(
        name: "webhooks",
        type_key: "webhook_type",
        types: -> { SendWebhookJob::WEBHOOK_SERVICES.keys },
        validate: lambda { |_step, at, load|
          at.call("`webhooks` needs the webhook endpoint of the organization") if load.key("organization")["webhook_endpoint"] == false
        },
        start: lambda { |context, recorder|
          next if context.scenario.key("organization")["webhook_endpoint"] == false

          context.bindings["organization"].webhook_endpoints.create!(webhook_url: URL)
          Scenarist::RecordedCalls::WebMock.capture(context, recorder, URL)
        }
      )
    end
  end
end

module Scenarios
  # The `activity_logs` step: the activity logs the app produced. In a scenario that reads them, they
  # are on, as with Kafka and ClickHouse, and their messages are kept instead of being sent.
  class ActivityLogs
    TOPIC = "scenarios_activity_logs"

    def install(config)
      config.use Scenarist::RecordedCalls.new(
        name: "activity_logs",
        type_key: "activity_type",
        types: -> { Clickhouse::ActivityLog::ACTIVITY_TYPES.values },
        start: ->(context, recorder) { record(context, recorder) if recorder.used?(context) }
      )
    end

    private

    def record(context, recorder)
      Env.merge(context, "LAGO_KAFKA_ACTIVITY_LOGS_TOPIC" => TOPIC)
      keep = ->(message) { recorder.record(context, JSON.parse(message[:payload])) if message[:topic] == TOPIC }
      context.host.instance_exec do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        producer = instance_double(WaterDrop::Producer)
        allow(Karafka).to receive(:producer).and_return(producer)
        allow(producer).to receive(:produce_async) { |message| keep.call(message) }
        allow(producer).to receive(:produce_many_async) { |messages| messages.each { |message| keep.call(message) } }
      end
    end
  end
end

module Scenarios
  # The rules of the Lago scenario files:
  # - a file says `kind: flow`, and starts with a comment: what it checks and the code that decides it;
  # - `pins: [BUG-PLANS-1]` marks a scenario that reproduces a known bug: it expects the correct values
  #   and runs as pending until the bug is fixed. A canary cannot pin a bug.
  class Policies
    PIN = /\A[A-Z]+(-[A-Z]+)*-\d+\z/

    def install(config)
      config.kind "flow"
      config.kind_required = true
      config.policy(stage: :source) do |file, invalid|
        unless File.foreach(file).first.to_s.start_with?("#")
          invalid.call("the file must start with a comment: what it checks and the code that decides it")
        end
      end
      config.key "pins",
        validate: lambda { |pins, at|
          valid = pins.is_a?(Array) && pins.any? && pins.all? { |pin| pin.is_a?(String) && PIN.match?(pin) }
          at.call("`pins` must be a list of bug ids, such as BUG-PLANS-1") unless valid
        },
        metadata: ->(pins) { pins ? {pending: "Known failure: #{pins.join(", ")}"} : {} }
      config.policy { |data, invalid| invalid.call("a canary cannot pin a bug") if data["canary"] && data.key?("pins") }
    end
  end
end
# rubocop:enable Rails, Lint/DuplicateRequire
