# frozen_string_literal: true

require "rails_helper"
require "sentry/rails/breadcrumb/active_support_logger"
require "sentry/rails/controller_transaction"

RSpec.describe Scim::RequestScrubbing, :premium, type: :request do
  let(:organization) { create(:organization, premium_integrations: ["scim"]) }
  let(:scim_token) { create(:scim_token, organization:) }
  let(:secret) { ScimToken.parse(scim_token.token).last }
  let(:headers) { {"Authorization" => "Bearer #{scim_token.token}"} }
  let(:address) { "jane.doe@example.invalid" }
  let(:raised_errors) { [] }

  before do
    Auth::AttemptsThrottle.store = ActiveSupport::Cache::MemoryStore.new
    headers
  end

  # Every message written while the block runs, at any level: in CI the Rails logger itself drops them all.
  def capture_log
    messages = []
    logger = Logger.new(StringIO.new, level: :debug, formatter: ->(_severity, _time, _program, message) { messages << message.to_s })
    Rails.logger.broadcast_to(logger)
    yield
    messages
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  def request_line(messages)
    lines = messages.select { it.start_with?("{") }.map { JSON.parse(it) }.select { it.key?("status") }
    expect(lines.size).to eq(1)
    lines.first
  end

  def error_entry(messages)
    entries = messages.select { it.start_with?("[SCIM]") }
    expect(entries.size).to eq(1)
    entries.first
  end

  # The local part and the domain cover the address written raw and with %40.
  def expect_no_address(text)
    expect(text).not_to match(/jane\.doe|example\.invalid/i)
  end

  def raise_in_action(error)
    allow(ScimTokens::TrackUsageService).to receive(:call).and_raise(error)
  end

  # A real violation, whose message quotes the value in its DETAIL line. The SQL holds the value too, as in production.
  def violate_unique_index
    allow(ScimTokens::TrackUsageService).to receive(:call) do
      ScimIdentity.transaction(requires_new: true) do
        ScimIdentity.connection.unprepared_statement do
          2.times { build(:scim_identity, organization:, external_id: address).save!(validate: false) }
        end
      end
    rescue ActiveRecord::RecordNotUnique => e
      raised_errors << e
      raise
    end
  end

  personal_requests = {
    "a valid application/scim+json body" => {
      type: "application/scim+json", body: '{"userName": "jane.doe@example.invalid"}', status: 404
    },
    "a valid application/json body" => {
      type: "application/json", body: '{"userName": "jane.doe@example.invalid"}', status: 404
    },
    "a malformed application/scim+json body" => {
      type: "application/scim+json", body: '{"jane.doe@example.invalid', status: 400
    },
    "a malformed application/json body" => {
      type: "application/json", body: '{"jane.doe@example.invalid', status: 400
    },
    "a query value" => {path: "/scim/v2/Users?filter=userName%20eq%20%22jane.doe@example.invalid%22", status: 404},
    "an encoded query value" => {path: "/scim/v2/Users?filter=jane.doe%40example.invalid", status: 404},
    "a bare query key" => {path: "/scim/v2/Users?jane.doe@example.invalid", status: 404},
    "an invalid query string" => {path: "/scim/v2/Users?a[=1&a=%ff&b=jane.doe@example.invalid", status: 400},
    "an invalid Content-Type" => {type: "jane.doe@example.invalid", status: 400},
    "a path" => {path: "/scim/v2/Users/jane.doe@example.invalid", logged_path: "/scim/v2/Users/[FILTERED]", status: 404},
    "an encoded path" => {
      path: "/scim/v2/Users/jane.doe%40example.invalid", logged_path: "/scim/v2/Users/[FILTERED]", status: 404
    }
  }

  def send_personal(variant)
    request_headers = headers.merge({"Content-Type" => variant[:type]}.compact)
    post(variant.fetch(:path, "/scim/v2/Users"), params: variant[:body], headers: request_headers)
  end

  describe "logs" do
    personal_requests.each do |label, variant|
      it "keeps the email of #{label} out of every line" do
        messages = capture_log { send_personal(variant) }

        expect(request_line(messages)).to include(
          "method" => "POST",
          "path" => variant.fetch(:logged_path, "/scim/v2/Users"),
          "status" => variant[:status],
          "params" => {},
          "organization_id" => organization.id,
          "scim_token_id" => scim_token.id
        )
        expect_no_address(messages.join("\n"))
        expect(messages.join("\n")).not_to include(secret)
      end
    end

    {
      "a UUID" => ["/scim/v2/Users/0b7e4f3a-1c2d-4e5f-8a9b-0c1d2e3f4a5b"] * 2,
      "a schema URN" => ["/scim/v2/Schemas/urn:ietf:params:scim:schemas:core:2.0:User"] * 2,
      "an encoded schema URN" => ["/scim/v2/Schemas/urn%3Aietf%3Aparams%3Ascim%3Aschemas%3Acore%3A2.0%3AUser"] * 2,
      "the User resource type name" => ["/scim/v2/ResourceTypes/User"] * 2,
      "the Group resource type name" => ["/scim/v2/ResourceTypes/Group"] * 2,
      "the Groups endpoint" => ["/scim/v2/Groups"] * 2,
      "the service provider configuration" => ["/scim/v2/ServiceProviderConfig"] * 2,
      "any other segment" => %w[/scim/v2/Users/foo /scim/v2/Users/[FILTERED]],
      "a segment that only starts like a known one" => %w[/scim/v2/Users%0Afoo /scim/v2/[FILTERED]],
      "a segment that only ends like a known one" => %w[/scim/v2/Users/janeUsers /scim/v2/Users/[FILTERED]],
      "a URN followed by an email" => [
        "/scim/v2/Schemas/urn:ietf:params:scim:schemas:jane.doe@example.invalid", "/scim/v2/Schemas/[FILTERED]"
      ]
    }.each do |label, (path, logged_path)|
      it "logs the expected path for #{label}" do
        messages = capture_log { get(path, headers:) }

        expect(request_line(messages)["path"]).to eq(logged_path)
      end
    end

    it "logs the token id, never the secret, when the token is refused" do
      wrong_secret = "a" * 43
      messages = capture_log do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer lago_scim_#{scim_token.id}_#{wrong_secret}"})
      end

      expect(request_line(messages)).to include("status" => 401, "organization_id" => nil, "scim_token_id" => scim_token.id)
      expect(messages.join("\n")).not_to include(wrong_secret)
    end

    it "keeps the email of a refused request out of every line" do
      messages = capture_log do
        post(
          "/scim/v2/Users/#{address}?filter=#{address}",
          params: {userName: address}.to_json,
          headers: {"Content-Type" => "application/scim+json"}
        )
      end

      expect(request_line(messages)).to include(
        "status" => 401, "path" => "/scim/v2/Users/[FILTERED]", "params" => {}, "scim_token_id" => nil
      )
      expect_no_address(messages.join("\n"))
    end

    it "logs no token id for a malformed token" do
      messages = capture_log { get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"}) }

      expect(request_line(messages)).to include("status" => 401, "scim_token_id" => nil)
    end

    it "gives the metrics the controller and the action only" do
      payloads = []
      recorder = ->(*, payload) { payloads << payload[:params] }

      ActiveSupport::Notifications.subscribed(recorder, "process_action.action_controller") do
        post(
          "/scim/v2/Users?filter=#{address}",
          params: {userName: address, controller: "foo"}.to_json,
          headers: headers.merge("Content-Type" => "application/scim+json")
        )
      end

      expect(payloads).to eq([{"controller" => "scim/base", "action" => "not_found"}])
    end
  end

  describe "error logs" do
    context "when the action raises with the email in its message" do
      before { raise_in_action(ArgumentError.new("Key (#{address})")) }

      it "logs the class and the backtrace, never the message" do
        messages = capture_log { get("/scim/v2/Users", headers:) }

        expect(response.status).to eq(500)
        expect(request_line(messages)).to include("status" => 500, "scim_token_id" => scim_token.id)
        first_line, *backtrace = error_entry(messages).lines(chomp: true)
        expect(first_line).to eq("[SCIM] ArgumentError: [FILTERED]")
        expect(backtrace).to include(%r{app/controllers/scim/base_controller\.rb:\d+:in .*track_usage})
        expect_no_address(messages.join("\n"))
      end
    end

    context "when a unique index is violated" do
      before { violate_unique_index }

      it "logs the SQLSTATE and the constraint, never the detail" do
        messages = capture_log { get("/scim/v2/Users", headers:) }

        expect(response.status).to eq(500)
        expect(raised_errors.sole.message).to include(address, "DETAIL")
        entry = error_entry(messages)
        expect(entry.lines.first.chomp).to eq(
          "[SCIM] ActiveRecord::RecordNotUnique: SQLSTATE 23505, constraint index_scim_identities_on_external_id"
        )
        expect(entry).not_to include("DETAIL")
        expect_no_address(entry)
        expect_no_address(request_line(messages).to_json)
      end
    end

    context "when a database error involves no constraint" do
      before do
        allow(ScimTokens::TrackUsageService).to receive(:call) do
          ScimIdentity.transaction(requires_new: true) do
            ScimIdentity.connection.execute("SELECT '#{address}'::uuid")
          end
        end
      end

      it "logs the SQLSTATE alone" do
        messages = capture_log { get("/scim/v2/Users", headers:) }

        entry = error_entry(messages)
        expect(entry.lines.first.chomp).to eq("[SCIM] ActiveRecord::StatementInvalid: SQLSTATE 22P02")
        expect_no_address(entry)
      end
    end

    {
      "without a result" => -> { PG::ConnectionBad.new("no route for jane.doe@example.invalid") },
      "whose result has no SQLSTATE" => lambda {
        PG::ConnectionBad.new("closed for jane.doe@example.invalid", result: Struct.new(:foo) { def error_field(*) = nil }.new)
      }
    }.each do |label, error|
      context "when the action raises a connection error #{label}" do
        before { raise_in_action(error.call) }

        it "logs only the class" do
          messages = capture_log { get("/scim/v2/Users", headers:) }

          expect(response.status).to eq(500)
          expect(error_entry(messages).lines.first.chomp).to eq("[SCIM] PG::ConnectionBad: [FILTERED]")
          expect_no_address(messages.join("\n"))
        end
      end
    end
  end

  describe "Sentry", :sentry do
    let(:traces_sample_rate) { nil }

    # The middleware copies the main hub for each request, and leaves the copy as the hub of the thread: the test client
    # goes on the main hub, whatever requests ran before.
    around do |example|
      thread_hub = Sentry.get_current_hub
      Thread.current.thread_variable_set(Sentry::THREAD_LOCAL, Sentry.get_main_hub)
      setup_sentry_test do |config|
        config.traces_sample_rate = traces_sample_rate
        # Sentry drops the transactions answered 404 by default, as these requests are.
        config.trace_ignore_status_codes = []
      end
      Sentry::Rails::Breadcrumb::ActiveSupportLogger.inject(Sentry::Rails::ACTIVE_SUPPORT_LOGGER_SUBSCRIPTION_ITEMS_DEFAULT)
      example.run
    ensure
      Sentry::Rails::Breadcrumb::ActiveSupportLogger.detach
      Thread.current.thread_variable_set(Sentry::THREAD_LOCAL, Sentry.get_main_hub)
      teardown_sentry_test
      Thread.current.thread_variable_set(Sentry::THREAD_LOCAL, thread_hub)
    end

    def sent_event
      expect(sentry_events.size).to eq(1)
      JSON.parse(sentry_events.first.to_h.to_json)
    end

    def breadcrumb(event, category)
      event.dig("breadcrumbs", "values").find { it["category"] == category }&.fetch("data")
    end

    # Rails drops the trailing slash after Sentry read the path.
    def post_personal_data
      post(
        "/scim/v2/Users/#{address}/?filter=#{CGI.escape(address)}&#{address}",
        params: {userName: address}.to_json,
        headers: headers.merge(
          "Content-Type" => "application/scim+json",
          "User-Agent" => "foo",
          "Referer" => "http://www.example.com/#{address}",
          "X-Original-URI" => "/scim/v2/Users/#{address}"
        )
      )
    end

    context "when the action raises with the email in its message" do
      before { raise_in_action(ArgumentError.new("Key (#{address})")) }

      it "reports an error with its class and backtrace, without the email" do
        post_personal_data

        event = sent_event
        expect(event["request"]).to include("method" => "POST", "url" => "http://www.example.com/scim/v2/Users/[FILTERED]")
        expect(event.dig("request", "headers")).to include("Content-Type" => "application/scim+json", "User-Agent" => "foo")
        expect(event.dig("request", "headers").keys).not_to include("Referer", "X-Original-Uri")
        expect(event["transaction"]).to eq("/scim/v2/Users/[FILTERED]")
        exception = event.dig("exception", "values").sole
        expect(exception).to include("type" => "ArgumentError", "value" => "[FILTERED]")
        expect(exception.dig("stacktrace", "frames")).to include(
          a_hash_including("abs_path" => a_string_ending_with("app/controllers/scim/base_controller.rb"))
        )
        expect(breadcrumb(event, "start_processing.action_controller")).to include(
          "path" => "/scim/v2/Users/[FILTERED]", "params" => {"controller" => "scim/base", "action" => "not_found"}
        )
        expect_no_address(event.to_json)
      end
    end

    context "when a unique index is violated" do
      before { violate_unique_index }

      it "reports the SQLSTATE and the constraint, never the detail or the SQL" do
        post_personal_data

        event = sent_event
        expect(raised_errors.sole.message).to include(address, "DETAIL")
        summary = "SQLSTATE 23505, constraint index_scim_identities_on_external_id"
        expect(event.dig("exception", "values").map { it.values_at("type", "value") }).to contain_exactly(
          ["PG::UniqueViolation", summary], ["ActiveRecord::RecordNotUnique", summary]
        )
        expect(breadcrumb(event, "sql.active_record").keys).to contain_exactly("name", "statement_name")
        expect(event.to_json).not_to include("INSERT INTO")
        expect_no_address(event.to_json)
      end
    end

    context "when the action reports a message" do
      before { allow(ScimTokens::TrackUsageService).to receive(:call) { Sentry.capture_message("foo") } }

      it "keeps an event that has no exception" do
        post_personal_data

        event = sent_event
        expect(event["message"]).to eq("foo")
        expect(event.dig("request", "url")).to eq("http://www.example.com/scim/v2/Users/[FILTERED]")
        expect_no_address(event.to_json)
      end
    end

    context "when the action raises outside the Sentry middleware" do
      before { raise_in_action(ArgumentError.new(address)) }

      it "reports the error without a request" do
        env = Rack::MockRequest.env_for(
          "/scim/v2/Users",
          "HTTP_AUTHORIZATION" => headers["Authorization"],
          "action_dispatch.request.path_parameters" => {controller: "scim/base", action: "not_found"}
        )

        Scim::BaseController.action(:not_found).call(env)

        event = sent_event
        expect(event).not_to have_key("request")
        expect(event.dig("exception", "values").sole).to include("type" => "ArgumentError", "value" => "[FILTERED]")
      end
    end

    context "when the next request, of another API, raises" do
      before { allow(ApiKeys::CacheService).to receive(:call).and_raise(ArgumentError, "foo") }

      it "leaves its event alone" do
        get("/scim/v2/Users", headers:)

        expect { get("/api/v1/customers?page=1", headers: {"Authorization" => "Bearer foo"}) }.to raise_error(ArgumentError)

        event = sent_event
        expect(event.dig("exception", "values").sole["value"]).to include("foo")
        expect(event.dig("request", "url")).to eq("http://www.example.com/api/v1/customers")
      end
    end

    context "with traces" do
      let(:traces_sample_rate) { 1.0 }

      it "keeps the email out of the transaction" do
        post_personal_data

        event = sent_event
        expect(event).to include("type" => "transaction", "transaction" => "/scim/v2/Users/[FILTERED]")
        expect(event.dig("request", "url")).to eq("http://www.example.com/scim/v2/Users/[FILTERED]")
        expect(breadcrumb(event, "process_action.action_controller")).to include(
          "status" => 404,
          "path" => "/scim/v2/Users/[FILTERED]",
          "params" => {"controller" => "scim/base", "action" => "not_found"}
        )
        expect_no_address(event.to_json)
      end

      # The Sentry subscriber that records these spans is not active in the specs.
      context "when the action records database spans" do
        before do
          allow(ScimTokens::TrackUsageService).to receive(:call) do
            Sentry.with_child_span(op: "db.sql.active_record", description: "SELECT '#{address}'") {}
            Sentry.with_child_span(op: "foo", description: "bar") {}
          end
        end

        it "keeps the SQL out of the database spans" do
          post_personal_data

          event = sent_event
          expect(event["spans"].map { it.values_at("op", "description") }).to contain_exactly(
            ["db.sql.active_record", "[FILTERED]"], ["foo", "bar"]
          )
          expect_no_address(event.to_json)
        end
      end

      # Sentry includes this module at boot when it is configured, which the specs do not do.
      context "when Sentry names the transaction after the action" do
        before do
          stub_const("Scim::BaseController", Class.new(Scim::BaseController) { include Sentry::Rails::ControllerTransaction })
        end

        it "keeps that name and the email out of the span" do
          post_personal_data

          event = sent_event
          expect(event["transaction"]).to eq("Scim::BaseController#not_found")
          span = event["spans"].find { it["op"] == "view.process_action.action_controller" }
          expect(span["data"]).to include(
            "path" => "/scim/v2/Users/[FILTERED]", "params" => {"controller" => "scim/base", "action" => "not_found"}
          )
          expect_no_address(event.to_json)
        end
      end
    end
  end

  describe "OpenTelemetry" do
    let(:exporter) { OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new }
    let(:tracer) do
      provider = OpenTelemetry::SDK::Trace::TracerProvider.new
      provider.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter))
      provider.tracer("rack")
    end

    def exported_attributes(path, attributes)
      span = tracer.start_span("POST", attributes:)
      OpenTelemetry::Instrumentation::Rack.with_span(span) { get(path, headers:) }
      span.finish

      exporter.finished_spans.sole.attributes
    end

    it "keeps the email out of the request span" do
      path = "/scim/v2/Users/#{address}"
      query = "filter=#{address}"

      attributes = exported_attributes(
        "#{path}?#{query}",
        {"http.method" => "GET", "http.target" => "#{path}?#{query}", "url.path" => path, "url.query" => query}
      )

      expect(attributes).to eq(
        "http.method" => "GET",
        "http.target" => "/scim/v2/Users/[FILTERED]",
        "url.path" => "/scim/v2/Users/[FILTERED]",
        "url.query" => "[FILTERED]"
      )
    end

    it "adds no attribute the span does not have" do
      expect(exported_attributes("/scim/v2/Users", {"http.method" => "GET"})).to eq("http.method" => "GET")
    end
  end

  describe "Datadog" do
    let(:span) do
      Struct.new(:tags) { def set_tag(name, value) = tags[name] = value }.new({})
    end

    it "sets the filtered path as the URL of the request span" do
      get("/scim/v2/Users/#{address}?filter=#{address}", headers:, env: {"datadog.rack_request_span" => span})

      expect(span.tags).to eq("http.url" => "/scim/v2/Users/[FILTERED]")
    end

    it "answers the same without a span" do
      get("/scim/v2/Users/#{address}", headers:)

      expect(response.status).to eq(404)
    end
  end
end
