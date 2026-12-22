# frozen_string_literal: true

module Scenarios
  module ClassMethods
    # One example per scenario of the file: one per block of `interfaces`, named after it.
    def scenario_examples(file)
      Scenarios::Loader.load_all(file).each do |scenario|
        # Each step aggregates its own failures, and the scenario stops after a failed step.
        metadata = {caller: ["#{File.expand_path(file)}:1"], aggregate_failures: false}
        metadata[:premium] = true if scenario.organization["premium"]
        metadata[:pending] = "Known failure: #{scenario.pins.join(", ")}" if scenario.pins
        description = scenario.interface ? "#{scenario.description} (#{scenario.interface})" : scenario.description

        it(description, *scenario.tags, **metadata) do
          scenario.canary ? expect_canary(scenario) : expect_scenario(scenario)
        end
      end
    end
  end

  # Runs GraphQL queries for a scenario: GraphQLHelper defines `controller`,
  # which a request spec already has.
  class GraphQLClient
    include GraphQLHelper
  end

  module Runner
    # The ENV of the process, before a scenario stubs it.
    ENV_BEFORE_SCENARIOS = ENV
    def expect_scenario(scenario)
      setup_scenario(scenario)
      scenario.steps.each_with_index do |step, index|
        mark_events if index == scenario.setup_size
        run_step(scenario, step)
      end
    ensure
      travel_back
    end

    def expect_canary(scenario)
      expect_scenario(scenario)
    rescue RSpec::Expectations::ExpectationNotMetError => e
      return if e.message.include?(scenario.canary["fails_with"])

      raise RSpec::Expectations::ExpectationNotMetError,
        "Canary failed for another reason than #{scenario.canary["fails_with"].inspect}:\n#{e.message}"
    else
      raise RSpec::Expectations::ExpectationNotMetError,
        "Canary passed: #{scenario.canary["guards"]} no longer asserts anything"
    end

    def scenario_expect(expectations, _step)
      expectations.each { |reference, expected| expect_match(reference, dereference(reference), expected) }
    end

    def expect_match(label, actual, expected, because: nil)
      expected = plain(expected)
      projected = project(plain(actual), expected)
      expect(projected).to eq(expected), lambda {
        explanation = because ? "\nBecause:\n#{because.gsub(/^/, "  ")}" : ""
        "#{label} does not match.#{explanation}\nExpected: #{expected.inspect}\nActual:   #{projected.inspect}"
      }
    end

    private

    def setup_scenario(scenario)
      settings = scenario.organization
      @scenario_env = {}
      @scenario_env["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"] = Scenarios::ACTIVITY_LOGS_TOPIC if scenario.activity_logs
      @scenario_env.merge!(Scenarios::SELF_SERVE_ENV) if settings["self_serve"]
      stub_env
      @scenario_api_version = scenario.api_version
      @scenario_organization = create(
        :organization,
        webhook_url: nil,
        feature_flags: settings.fetch("feature_flags", []),
        premium_integrations: settings.fetch("premium_integrations", [])
      )
      @scenario_bindings = {"organization" => @scenario_organization}
      create_sandbox(settings["sandbox"]) if settings.key?("sandbox")
      @scenario_deliveries = []
      @scenario_logs = []
      @scenario_cursors = {"webhooks" => 0, "activity_logs" => 0}
      record_webhooks unless settings["webhook_endpoint"] == false
      record_activity_logs if scenario.activity_logs
    end

    # ENV as the scenario sets it, over the ENV of the process.
    def stub_env
      stub_const("ENV", ENV_BEFORE_SCENARIOS.to_h.merge(@scenario_env)) if @scenario_env.any?
    end

    # Changes the organization in the middle of a scenario: each key given
    # replaces the value of the `organization` of the file. Binds nothing.
    def scenario_organization(settings, _step)
      attributes = settings.slice("feature_flags", "premium_integrations")
      @scenario_organization.update!(attributes) if attributes.any?
      if settings.key?("self_serve")
        @scenario_env.except!(*Scenarios::SELF_SERVE_ENV.keys)
        @scenario_env.merge!(Scenarios::SELF_SERVE_ENV) if settings["self_serve"]
        stub_const("ENV", ENV_BEFORE_SCENARIOS.to_h.merge(@scenario_env))
      end
      nil
    end

    # The sandbox of the organization, bound as `$sandbox`. Its webhooks and
    # activity logs are not read.
    def create_sandbox(settings)
      @scenario_bindings["sandbox"] = create(
        :organization, :sandbox,
        production_organization: @scenario_organization,
        self_serve: @scenario_organization.self_serve,
        webhook_url: nil,
        feature_flags: settings.fetch("feature_flags", []),
        premium_integrations: settings.fetch("premium_integrations", [])
      )
    end

    # The bodies the app posts to the endpoint of the organization, in order.
    def record_webhooks
      @scenario_organization.webhook_endpoints.create!(webhook_url: Scenarios::WEBHOOK_URL)
      stub_request(:post, Scenarios::WEBHOOK_URL).to_return do |request|
        @scenario_deliveries << JSON.parse(request.body)
        {status: 200, body: ""}
      end
    end

    # Activity logs are on, as with Kafka and ClickHouse, and their messages
    # are kept instead of being sent.
    def record_activity_logs
      allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      producer = instance_double(WaterDrop::Producer)
      allow(Karafka).to receive(:producer).and_return(producer)
      allow(producer).to receive(:produce_async) { |message| keep_activity_log(message) }
      allow(producer).to receive(:produce_many_async) { |messages| messages.each { keep_activity_log(it) } }
    end

    def keep_activity_log(message)
      @scenario_logs << JSON.parse(message[:payload]) if message[:topic] == Scenarios::ACTIVITY_LOGS_TOPIC
    end

    # The `webhooks` and `activity_logs` steps read what came after the `setup` resources.
    def mark_events
      @scenario_cursors = {"webhooks" => @scenario_deliveries.size, "activity_logs" => @scenario_logs.size}
    end

    def run_step(scenario, step)
      action = step["action"]
      frame = "#{RSpec::Core::Metadata.relative_path(scenario.file)}:#{step["line"]}:in '#{step["label"]}'"
      # `expect` next to the action compares its result once the step has run.
      inline = step["options"].key?("expect")
      expected = step["options"]["expect"]
      step = step.merge("options" => step["options"].except("expect"))
      aggregate_failures(step["label"]) do
        scenario_travel(resolve_references(step["at"]), step) if step["at"]
        result = if Scenarios::HTTP_VERBS.include?(action)
          scenario_request(action, step["args"], step)
        else
          args = (action == "value" && step["args"].key?("text")) ? step["args"] : resolve_references(step["args"])
          send(:"scenario_#{action}", args, step)
        end
        perform_all_enqueued_jobs
        unless step["options"].key?("error")
          @scenario_bindings[step["name"]] = result if step["name"]
          # A run of a repeat with `as`: its result takes its place in the list bound under that name.
          (@scenario_bindings[step["collect"].first] ||= [])[step["collect"].last] = result if step["collect"]
        end
        expect_match("The result of #{step["label"]}", result, resolve_references(expected), because: step["because"]) if inline
      end
    rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised with the YAML line on top
      raise with_frame(e, frame)
    end

    def with_frame(error, frame)
      [error, *(error.all_exceptions if error.respond_to?(:all_exceptions))].each do |each_error|
        each_error.set_backtrace([frame, *each_error.backtrace])
      end
      error
    end

    ### Builders

    Scenarios::API_BUILDERS.each do |action, builder|
      define_method(:"scenario_#{action}") do |args, step|
        body = {builder[:root] => args}
        scenario_request("post", builder[:path], step, body:, root: builder[:root])
      end
    end

    def scenario_api_key(args, step)
      organization = resolve_references(step["options"]).fetch("organization", @scenario_organization)
      api_key = create(:api_key, organization:, name: step["name"],
        permissions: args.fetch("permissions", ApiKey.default_permissions))
      (@scenario_api_key_ids ||= []) << api_key.id
      api_key
    end

    # A member of the organization, and of its sandbox when it has one, with the same role.
    def scenario_membership(args, _step)
      role = args.fetch("role", "admin")
      membership = create(:membership, organization: @scenario_organization, role: predefined_role(role))
      if (sandbox = @scenario_bindings["sandbox"])
        create(:membership, organization: sandbox, user: membership.user, role: predefined_role(role))
      end
      scenario_roles[membership.id] = role
      membership
    end

    # The admin member that runs the GraphQL steps without `user`.
    def default_admin
      @scenario_admin ||= scenario_membership({}, nil)
    end

    def scenario_value(args, _step)
      return args.fetch("value") unless args.key?("text")

      args["text"].gsub(Scenarios::PATH_REFERENCE) { |reference| dereference(reference).to_s }
    end

    ### Requests

    # The key created with the organization: the keys a scenario adds in `setup` are used only when a step names them.
    def default_api_key(organization)
      organization.api_keys.where.not(id: @scenario_api_key_ids || []).order(:created_at, :id).first
    end

    def scenario_request(verb, path, step, body: nil, root: nil)
      options = resolve_references(step["options"])
      path = path.gsub(Scenarios::PATH_REFERENCE) { |reference| CGI.escapeURIComponent(dereference(reference).to_s) }
      path = "/api/v#{@scenario_api_version}/#{path}" unless path.start_with?("/")
      # A query string written in the path is kept, and `params` are added to it.
      path = "#{path}#{path.include?("?") ? "&" : "?"}#{options["params"].to_query}" if options["params"].present?
      key = options["api_key"] || default_api_key(options.fetch("organization", @scenario_organization))
      headers = {"Content-Type" => "application/json", "Accept" => "application/json",
                 "Authorization" => "Bearer #{key.value}"}
      body ||= options["body"]
      send(verb, path, params: (verb == "get" || body.nil?) ? nil : body.to_json, headers:)

      parsed = response_body
      if options.key?("error")
        expect_error(options["error"], {"status" => response.status, "code" => parsed.try(:[], "code"),
                                        "details" => parsed.try(:[], "error_details") || parsed.try(:[], "details")})
        return
      end
      if response.status >= 400
        raise RSpec::Expectations::ExpectationNotMetError,
          "#{verb.upcase} #{path} answered #{response.status}: #{response.body}"
      end

      root ||= options["response_root"] unless options["raw"]
      read_response(parsed, root, options["raw"], "#{verb.upcase} #{path}")
    end

    # The value under `root` of the response; without a root, the response
    # without its single key, unless `raw` keeps it whole.
    def read_response(body, root, raw, request)
      return rooted(body, raw) unless root
      return body.fetch(root) if body.is_a?(Hash) && body.key?(root)

      raise RSpec::Expectations::ExpectationNotMetError, "#{request} answered without `#{root}`: #{body.to_json}"
    end

    def response_body
      return response.body unless response.media_type.to_s.include?("json")
      return {} if response.body.blank?

      JSON.parse(response.body)
    end

    def rooted(body, raw)
      return body if raw || !body.is_a?(Hash)

      rest = body.except("meta")
      (rest.size == 1) ? rest.values.first : body
    end

    def scenario_graphql(query, step)
      options = resolve_references(step["options"])
      membership = options["user"] || default_admin
      organization = options.fetch("organization", @scenario_organization)
      role = scenario_roles.fetch(membership.id)
      membership = membership.user.memberships.find_by!(organization:) unless membership.organization == organization
      permissions = options.fetch("permissions") { Permission.permissions_hash(role) }
      result = Scenarios::GraphQLClient.new.execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        current_membership: membership,
        permissions:,
        query:,
        variables: options.fetch("variables", {})
      ).to_h
      errors = result["errors"]

      if options.key?("error")
        extensions = errors&.first&.fetch("extensions", {}) || {}
        expect_error(options["error"], extensions.slice("status", "code", "details"))
        return
      end
      if errors.present?
        raise RSpec::Expectations::ExpectationNotMetError, "GraphQL answered errors: #{errors.to_json}"
      end
      return result if options["raw"]

      data = result.fetch("data")
      (data.size == 1) ? data.values.first : data
    end

    def expect_error(expected, actual)
      expected = plain(expected)
      expected = expected.merge("details" => {"~exact" => expected["details"]}) if expected.key?("details")
      projected = project(actual, expected)
      expect(projected).to eq(expected), lambda {
        "the error does not match.\nExpected: #{expected.inspect}\nActual:   #{projected.inspect}"
      }
    end

    ### Time and events

    # Moves the clock to the time and lets it run from there, unlike travel_to.
    def scenario_travel(time, _step)
      offset = Time.iso8601(time).to_f - Process.clock_gettime(Process::CLOCK_REALTIME, :float_second)
      travel_back
      simple_stubs.stub_object(Time, :now) { at(Process.clock_gettime(Process::CLOCK_REALTIME, :float_second) + offset) }
      simple_stubs.stub_object(Date, :today) { Time.now.getlocal.to_date }
      simple_stubs.stub_object(DateTime, :now) { Time.now.getlocal.to_datetime }
      nil
    end

    # Runs the billing clocks at the current time of the example (ScenariosHelper#perform_billing).
    def scenario_perform_billing(_args, _step)
      perform_billing
      nil
    end

    def scenario_webhooks(args, _step)
      take_events("webhooks", @scenario_deliveries, "webhook_type", args)
    end

    def scenario_activity_logs(args, _step)
      take_events("activity_logs", @scenario_logs, "activity_type", args)
    end

    # The events recorded since the previous step of the same action, of the types asked.
    def take_events(action, events, type_key, args)
      patterns = (args || {}).fetch("types", ["*"])
      taken = events[@scenario_cursors[action]..]
      @scenario_cursors[action] = events.size
      taken.select { |event| patterns.any? { |pattern| File.fnmatch(pattern, event[type_key].to_s) } }
    end

    ### References

    def resolve_references(value)
      case value
      when Hash then value.to_h { |key, each_value| [key, resolve_references(each_value)] }
      when Array then value.map { |item| resolve_references(item) }
      when String then resolve_string(value)
      else value
      end
    end

    def resolve_string(value)
      return dereference(value) if value.start_with?("$")
      return value unless value.start_with?("@")

      match = Scenarios::TIME.match(value)
      offset = match[:count] ? Integer(match[:count]) * Scenarios::TIME_UNITS.fetch(match[:unit]) : 0
      (Time.now.utc + ((match[:sign] == "-") ? -offset : offset)).iso8601
    end

    def dereference(reference)
      match = Scenarios::REFERENCE.match(reference)
      value = @scenario_bindings.fetch(match[:name])
      return value unless match[:path]

      match[:path].split(".").reduce(plain(value)) do |object, key|
        object.is_a?(Array) ? object.fetch(Integer(key)) : object.fetch(key)
      rescue IndexError, ArgumentError, TypeError, NoMethodError
        raise Scenarios::InvalidScenario, "#{reference}: no `#{key}` in #{object.inspect[0, 300]}"
      end
    end

    # Records become their attributes, and keys become strings.
    def plain(value)
      case value
      when ActiveRecord::Base then plain(value.attributes)
      when Hash then value.to_h { |key, each_value| [key.to_s, plain(each_value)] }
      when Array then value.map { |item| plain(item) }
      else value
      end
    end

    def scenario_roles
      @scenario_roles ||= {}
    end

    def predefined_role(code)
      Role.find_by(code:, organization_id: nil) || create(:role, code.to_sym)
    end

    ### Matchers

    # The actual value, shaped like the expected one: equal to it when it matches.
    def project(actual, expected)
      case expected
      when Hash
        case expected.keys.sort
        when ["~length"], ["~length", "~match"] then project_length(actual, expected)
        when ["~unordered"] then project_unordered(actual, expected)
        when ["~exact"] then project_exact(actual, expected)
        when ["~not"] then (actual == expected["~not"]) ? actual : expected
        when ["~format"] then Scenarios::FORMATS.fetch(expected["~format"]).match?(actual.to_s) ? expected : actual
        when ["~time"] then same_time?(actual, expected["~time"]) ? expected : actual
        when ["~decimal"] then same_decimal?(actual, expected["~decimal"]) ? expected : actual
        when ["~json"] then project_json(actual, expected)
        else project_hash(actual, expected)
        end
      when Array
        return actual unless actual.is_a?(Array)

        actual.each_with_index.map { |item, index| project(item, expected[index] || expected.last) }
      else
        actual
      end
    end

    def project_hash(actual, expected)
      return actual unless actual.is_a?(Hash)

      expected.to_h { |key, value| [key, actual.key?(key) ? project(actual[key], value) : Scenarios::MISSING] }
    end

    def project_exact(actual, expected)
      keys = expected["~exact"]
      unless keys.is_a?(Hash)
        exact = exact_hashes(keys)
        projected = project(actual, exact)
        return (projected == exact) ? expected : projected
      end
      return actual unless actual.is_a?(Hash)

      keys = keys.transform_values { |value| exact_hashes(value) }
      projected = actual.to_h { |key, value| [key, keys.key?(key) ? project(value, keys[key]) : value] }
      keys.each_key { |key| projected[key] = Scenarios::MISSING unless actual.key?(key) }
      (projected == keys) ? expected : projected
    end

    # Every hash under `~exact` is exact too, inside `~unordered` and `~json` included.
    def exact_hashes(value)
      case value
      when Hash
        case value.keys.sort
        when ["~unordered"], ["~json"], ["~length", "~match"] then value.transform_values { |each_value| exact_hashes(each_value) }
        when *Scenarios::MATCHERS then value
        else {"~exact" => value}
        end
      when Array then value.map { |item| exact_hashes(item) }
      else value
      end
    end

    # A list of `~length` items, which as a whole matches `~match` when it is given.
    def project_length(actual, expected)
      return actual unless actual.is_a?(Array)

      projected = {"~length" => actual.size}
      projected["~match"] = project(actual, expected["~match"]) if expected.key?("~match")
      (projected == expected) ? expected : projected
    end

    def project_unordered(actual, expected)
      items = expected["~unordered"]
      return actual unless actual.is_a?(Array)

      remaining = actual.dup
      matched = items.all? do |item|
        index = remaining.index { |candidate| project(candidate, item) == item }
        index && remaining.delete_at(index).then { true }
      end
      return expected if matched && remaining.empty?

      actual.map { |item| project(item, items.first) }
    end

    def project_json(actual, expected)
      parsed = begin
        JSON.parse(actual) if actual.is_a?(String)
      rescue JSON::ParserError
        nil
      end
      return actual if parsed.nil?

      projected = project(parsed, expected["~json"])
      (projected == expected["~json"]) ? expected : projected
    end

    def same_decimal?(actual, expected)
      actual_value = decimal(actual)
      !actual_value.nil? && actual_value == decimal(expected)
    end

    def decimal(value)
      case value
      when Rational, Integer then Rational(value)
      when Float, String, BigDecimal then Rational(value.to_s)
      end
    rescue ArgumentError, ZeroDivisionError
      nil
    end

    # To the second: `@now` resolves on a running clock.
    def same_time?(actual, expected)
      Time.iso8601(actual.to_s).to_i == Time.iso8601(expected.to_s).to_i
    rescue ArgumentError
      false
    end
  end
end
