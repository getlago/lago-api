# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scim::BaseController do
  let(:organization) { create(:organization, premium_integrations: ["scim"]) }
  let(:scim_token) { create(:scim_token, organization:) }
  let(:headers) { {"Authorization" => "Bearer #{scim_token.token}"} }
  let(:error_schema) { ["urn:ietf:params:scim:api:messages:2.0:Error"] }

  before { Auth::AttemptsThrottle.store = ActiveSupport::Cache::MemoryStore.new }

  def count_scim_token_queries
    queries = 0
    counter = ->(*, payload) { queries += 1 if payload[:sql].include?("scim_tokens") }
    result = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    [result, queries]
  end

  def expect_scim_error(status, detail, scim_type: nil)
    expect(response.status).to eq(status)
    expect(response.media_type).to eq("application/scim+json")
    expect(json).to eq({schemas: error_schema, status: status.to_s, detail:, scimType: scim_type}.compact)
  end

  def expect_unauthorized
    expect_scim_error(401, "Unauthorized")
    expect(response.headers["WWW-Authenticate"]).to eq("Bearer")
  end

  # Every input that Rails itself refuses with a 400 as soon as something reads the params or the format.
  malformed_bodies = {
    "a malformed application/json body" => {
      headers: {"Content-Type" => "application/json"}, params: '{"userName": "a@b.example'
    },
    "a malformed application/scim+json body" => {
      headers: {"Content-Type" => "application/scim+json"}, params: '{"userName": "a@b.example'
    },
    "a body that is not an object" => {headers: {"Content-Type" => "application/scim+json"}, params: "[1]"},
    "a body that is not valid UTF-8" => {
      headers: {"Content-Type" => "application/scim+json"}, params: "{\"userName\": \"\xff\"}"
    },
    "a body with invalid UTF-8 outside any string" => {
      headers: {"Content-Type" => "application/scim+json"}, params: "{\"userName\": \"foo\" /* \xff */}"
    },
    "a lone surrogate escape in a value" => {
      headers: {"Content-Type" => "application/scim+json"}, params: '{"userName": "\udc00"}'
    },
    "a lone surrogate escape followed by a null byte" => {
      headers: {"Content-Type" => "application/scim+json"}, params: '{"userName": "\udc00\u0000"}'
    },
    "a lone surrogate escape in a key" => {
      headers: {"Content-Type" => "application/scim+json"}, params: '{"userName\udc00": "foo"}'
    },
    "a lone surrogate escape in an array" => {
      headers: {"Content-Type" => "application/scim+json"}, params: '{"emails": [{"value": "\udc00"}]}'
    }
  }
  malformed_envelopes = {
    "an invalid query string" => {path: "/scim/v2/Users?a[=1&a=%ff"},
    "an invalid Content-Type" => {headers: {"Content-Type" => "foo"}},
    "an invalid Accept" => {headers: {"Accept" => "foo"}}
  }
  unsupported_bodies = {
    "a text/plain body" => {headers: {"Content-Type" => "text/plain"}, params: '{"userName": "foo"}'},
    "a form body" => {headers: {"Content-Type" => "application/x-www-form-urlencoded"}, params: "userName=foo"}
  }
  malformed_requests = malformed_bodies.merge(malformed_envelopes, unsupported_bodies)

  def send_malformed(variant, auth_headers)
    post(
      variant.fetch(:path, "/scim/v2/Users"),
      params: variant[:params],
      headers: auth_headers.merge(variant.fetch(:headers, {}))
    )
  end

  describe "callback order" do
    it "parses the body last, after every refusal and the usage tracking" do
      before_callbacks = described_class._process_action_callbacks.select { it.kind == :before }.map(&:filter)

      expect(before_callbacks.last(5)).to eq(
        %i[authenticate throttle_token authorize_organization track_usage parse_body]
      )
      expect(before_callbacks).not_to include(:set_json_format)
    end
  end

  describe "authentication", :premium do
    {
      "no Authorization header" => nil,
      "a Basic scheme" => "Basic xyz",
      "a Bearer token that is not a SCIM token" => "Bearer foo",
      "a SCIM prefix without id or secret" => "Bearer lago_scim_abc",
      "a Bearer header with no token" => "Bearer "
    }.each do |label, authorization|
      it "answers 401 without querying scim_tokens for #{label}" do
        request_headers = authorization ? {"Authorization" => authorization} : {}

        _result, queries = count_scim_token_queries { get("/scim/v2/Users", headers: request_headers) }

        expect_unauthorized
        expect(queries).to eq(0)
      end
    end

    it "accepts a lowercase bearer scheme" do
      get("/scim/v2/Users", headers: {"Authorization" => "bearer #{scim_token.token}"})

      expect_scim_error(404, "Resource not found")
      expect(scim_token.reload.last_used_at).to be_present
    end

    it "accepts several spaces after the Bearer scheme" do
      get("/scim/v2/Users", headers: {"Authorization" => "Bearer   #{scim_token.token}"})

      expect_scim_error(404, "Resource not found")
    end

    it "answers 401 for an unknown token id" do
      get("/scim/v2/Users", headers: {"Authorization" => "Bearer lago_scim_#{SecureRandom.uuid}_#{"a" * 43}"})

      expect_unauthorized
    end

    it "answers 401 for a wrong secret" do
      get("/scim/v2/Users", headers: {"Authorization" => "Bearer lago_scim_#{scim_token.id}_#{"a" * 43}"})

      expect_unauthorized
      expect(scim_token.reload.last_used_at).to be_nil
    end

    context "with an expired token" do
      let(:scim_token) { create(:scim_token, organization:, expires_at: 1.hour.from_now) }

      before { scim_token }

      it "answers 401" do
        travel_to(2.hours.from_now) { get("/scim/v2/Users", headers:) }

        expect_unauthorized
      end
    end

    it "answers 401 for a revoked token" do
      token = scim_token.token
      scim_token.discard!

      get("/scim/v2/Users", headers: {"Authorization" => "Bearer #{token}"})

      expect_unauthorized
    end

    malformed_requests.each do |label, variant|
      it "answers 401 to #{label} without a valid token" do
        send_malformed(variant, {})
        expect_unauthorized

        send_malformed(variant, {"Authorization" => "Bearer foo"})
        expect_unauthorized
      end
    end
  end

  describe "authorization" do
    context "when the organization has no scim premium integration", :premium do
      let(:organization) { create(:organization, premium_integrations: []) }

      it "answers 403 without recording a use of the token" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(403, "Forbidden")
        expect(scim_token.reload.last_used_at).to be_nil
      end

      malformed_requests.each do |label, variant|
        it "answers 403 to #{label}" do
          send_malformed(variant, headers)

          expect_scim_error(403, "Forbidden")
        end
      end
    end

    context "without a premium license" do
      it "answers 403" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(403, "Forbidden")
      end
    end

    context "when the organization awaits a payment method", :premium do
      include_context "with self-serve enabled"

      let(:organization) do
        create(:organization, :self_serve, activation_status: "pending_payment_method", premium_integrations: ["scim"])
      end

      it "answers 403" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(403, "Forbidden")
      end
    end

    context "when the organization is pending deletion", :premium do
      let(:organization) { create(:organization, premium_integrations: ["scim"], deletion_requested_at: Time.current) }

      it "answers 403 and does not count a use of the token" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(403, "Forbidden")
        expect(scim_token.reload.last_used_at).to be_nil
      end
    end

    context "with a sandbox organization", :premium do
      let(:organization) { create(:organization, :sandbox, premium_integrations: ["scim"]) }

      it "lets the token through like any other organization" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(404, "Resource not found")
        expect(scim_token.reload.last_used_at).to be_present
      end
    end
  end

  describe "routing" do
    it "answers the SCIM 401 under /scim/v2 and keeps the Lago 404 elsewhere" do
      get "/scim/v2/anything"

      expect_unauthorized

      get "/api/unknown"
      expect(response).to be_not_found_error("resource")
    end
  end

  describe "allowed requests", :premium do
    it "answers the SCIM 404 on GET /scim/v2/Users" do
      get("/scim/v2/Users", headers:)

      expect_scim_error(404, "Resource not found")
    end

    it "answers the SCIM 404 on POST /scim/v2/Groups/abc" do
      post(
        "/scim/v2/Groups/abc",
        params: {displayName: "Admins"}.to_json,
        headers: headers.merge("Content-Type" => "application/scim+json")
      )

      expect_scim_error(404, "Resource not found")
    end

    it "answers the SCIM 404 on GET /scim/v2" do
      get("/scim/v2", headers:)

      expect_scim_error(404, "Resource not found")
    end

    it "answers 404 on HEAD" do
      head("/scim/v2/Users", headers:)

      expect(response.status).to eq(404)
      expect(response.media_type).to eq("application/scim+json")
    end

    it "answers the SCIM 404 on OPTIONS" do
      process(:options, "/scim/v2/Users", headers:)

      expect_scim_error(404, "Resource not found")
    end

    context "when a record is not found" do
      before { allow(ScimTokens::TrackUsageService).to receive(:call).and_raise(ActiveRecord::RecordNotFound) }

      it "answers the SCIM 404" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(404, "Resource not found")
      end
    end

    context "when an unexpected error is raised" do
      before { allow(ScimTokens::TrackUsageService).to receive(:call).and_raise(ActiveRecord::StatementInvalid) }

      it "answers the SCIM 500" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(500, "Internal server error")
      end
    end

    it "writes last_used_at at most once a minute" do
      freeze_time do
        get("/scim/v2/Users", headers:)
        first_use = scim_token.reload.last_used_at
        expect(first_use).to eq(Time.current)

        travel(30.seconds)
        get("/scim/v2/Users", headers:)
        expect(scim_token.reload.last_used_at).to eq(first_use)

        travel(31.seconds)
        get("/scim/v2/Users", headers:)
        expect(scim_token.reload.last_used_at).to eq(Time.current)
      end
    end

    context "when the request carries another organization" do
      let(:other_organization) { create(:organization, premium_integrations: []) }
      let(:other_token) { create(:scim_token, organization: other_organization) }

      before { other_token }

      it "authenticates as the organization of the token" do
        get(
          "/scim/v2/Users/#{other_organization.id}",
          params: {organization_id: other_organization.id},
          headers: headers.merge("X-Lago-Organization" => other_organization.id)
        )

        expect_scim_error(404, "Resource not found")
        expect(scim_token.reload.last_used_at).to be_present
        expect(other_token.reload.last_used_at).to be_nil
      end
    end
  end

  describe "request parsing", :premium do
    malformed_bodies.each do |label, variant|
      it "answers 400 invalidSyntax to #{label}" do
        send_malformed(variant, headers)

        expect_scim_error(400, "Request body must be a valid JSON object", scim_type: "invalidSyntax")
      end
    end

    malformed_envelopes.each do |label, variant|
      it "answers 400 without scimType to #{label}" do
        send_malformed(variant, headers)

        expect_scim_error(400, "Invalid request")
      end
    end

    it "accepts an empty body" do
      post("/scim/v2/Users", params: "", headers: headers.merge("Content-Type" => "application/scim+json"))

      expect_scim_error(404, "Resource not found")
    end

    unsupported_bodies.each do |label, variant|
      it "answers 415 to #{label}" do
        send_malformed(variant, headers)

        expect_scim_error(415, "Content-Type must be application/scim+json or application/json")
      end
    end

    # The request helpers always set a Content-Type.
    context "when a body has no Content-Type" do
      def status_without_content_type(authorization)
        env = Rack::MockRequest.env_for(
          "/scim/v2/Users", :method => "POST", :input => '{"userName": "foo"}', "HTTP_AUTHORIZATION" => authorization
        )
        expect(env).not_to have_key("CONTENT_TYPE")
        status, _headers, body = Rails.application.call(env)
        # Runs the end of the request, which would otherwise happen during another example.
        body.close
        status
      end

      it "answers 415, or 401 without a valid token" do
        expect(status_without_content_type(headers["Authorization"])).to eq(415)
        expect(status_without_content_type("Bearer foo")).to eq(401)
      end
    end

    it "accepts an empty body of another media type" do
      post("/scim/v2/Users", params: "", headers: headers.merge("Content-Type" => "text/plain"))

      expect_scim_error(404, "Resource not found")
    end

    it "reports the json format to the instrumentation, whatever the Accept header" do
      formats = []
      recorder = ->(*, payload) { formats << payload[:format] }

      ActiveSupport::Notifications.subscribed(recorder, "process_action.action_controller") do
        get("/scim/v2/Users", headers: headers.merge("Accept" => "text/html"))
      end

      expect(formats).to eq([:json])
    end

    # No action of the base controller reads its params, so this one renders them.
    context "with an action that reads its params" do
      let(:controller) do
        Class.new(described_class) do
          def create
            render(json: params.to_unsafe_h)
          end
        end
      end
      let(:path_parameters) { {controller: "scim/echo", action: "create", id: "from-path"} }

      before { stub_const("Scim::EchoController", controller) }

      def params_seen_by_action(body, content_type:, query: "")
        env = Rack::MockRequest.env_for(
          "/scim/v2/Echo/#{CGI.escape(path_parameters[:id])}#{query}",
          :method => "POST",
          :input => body,
          "CONTENT_TYPE" => content_type,
          "HTTP_AUTHORIZATION" => headers["Authorization"],
          "action_dispatch.request.path_parameters" => path_parameters
        )
        status, _headers, response_body = Scim::EchoController.action(:create).call(env)
        rendered = +""
        response_body.each { rendered << it }

        expect(status).to eq(200)
        JSON.parse(rendered)
      end

      ["application/scim+json", "application/scim+json; charset=utf-8", "application/json"].each do |content_type|
        it "gives it the body sent as #{content_type}" do
          body = {userName: "zoé@acme.example", name: {givenName: "Zoé"}, emails: [{primary: true}]}.to_json

          expect(params_seen_by_action(body, content_type:, query: "?count=5")).to eq(
            "userName" => "zoé@acme.example",
            "name" => {"givenName" => "Zoé"},
            "emails" => [{"primary" => true}],
            "count" => "5",
            "controller" => "scim/echo",
            "action" => "create",
            "id" => "from-path"
          )
        end
      end

      it "keeps the path parameters over body keys of the same name" do
        body = {id: "from-body", controller: "other", action: "destroy"}.to_json

        expect(params_seen_by_action(body, content_type: "application/scim+json")).to eq(
          "id" => "from-path", "controller" => "scim/echo", "action" => "create"
        )
      end

      it "removes the nulls of an array, like Rails, and keeps the others" do
        body = '{"emails": [null], "phones": [{"value": null}, null], "title": null, "name": {"givenName": null}}'

        expect(params_seen_by_action(body, content_type: "application/scim+json")).to include(
          "emails" => [], "phones" => [{"value" => nil}], "title" => nil, "name" => {"givenName" => nil}
        )
      end

      it "strips the null bytes of the body" do
        body = '{"userName": "a\u0000b"}'

        expect(params_seen_by_action(body, content_type: "application/scim+json")).to include("userName" => "ab")
      end

      it "strips the null bytes of the query string of a request without a body" do
        expect(params_seen_by_action("", content_type: "application/scim+json", query: "?filter=a%00b")).to eq(
          "filter" => "ab", "controller" => "scim/echo", "action" => "create", "id" => "from-path"
        )
      end

      it "keeps the path parameters over a body key that only differs by a null byte" do
        body = '{"id\u0000": "from-body"}'

        expect(params_seen_by_action(body, content_type: "application/scim+json")).to eq(
          "id" => "from-path", "controller" => "scim/echo", "action" => "create"
        )
      end

      it "keeps the path parameters over a query key that only differs by a null byte" do
        expect(params_seen_by_action("", content_type: "application/scim+json", query: "?id%00=from-query")).to eq(
          "id" => "from-path", "controller" => "scim/echo", "action" => "create"
        )
      end

      context "when a path parameter holds a null byte" do
        let(:path_parameters) { super().merge(id: "from\u0000-path") }

        it "strips it" do
          expect(params_seen_by_action("", content_type: "application/scim+json")).to eq(
            "id" => "from-path", "controller" => "scim/echo", "action" => "create"
          )
        end
      end

      context "when a callback has read the params before the body is parsed" do
        let(:controller) { Class.new(super()) { prepend_before_action { params } } }

        it "still gives it the body" do
          body = {userName: "foo"}.to_json

          expect(params_seen_by_action(body, content_type: "application/scim+json")).to include("userName" => "foo")
        end
      end
    end
  end

  describe "throttling", :premium do
    context "when the per-token limit is 0" do
      before do
        rules = Auth::AttemptsThrottle::RULES.merge(
          scim_requests_per_token: Auth::AttemptsThrottle::Rule.new(
            limit: 0, period: 1.minute, identifier: :scim_token, retry_after: true
          )
        )
        stub_const("Auth::AttemptsThrottle::RULES", rules)
      end

      it "answers 429 without recording a use of the token" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(429, "Too many requests")
        expect(scim_token.reload.last_used_at).to be_nil
      end

      malformed_requests.each do |label, variant|
        it "answers 429 to #{label}" do
          send_malformed(variant, headers)

          expect_scim_error(429, "Too many requests")
        end
      end
    end

    malformed_requests.each do |label, variant|
      context "when one IP has sent 30 requests with #{label} and a missing or malformed token" do
        before do
          freeze_time
          15.times do
            send_malformed(variant, {})
            send_malformed(variant, {"Authorization" => "Bearer foo"})
          end
        end

        it "has counted each of them, so the next one answers 429" do
          expect_unauthorized

          send_malformed(variant, {})

          expect_scim_error(429, "Too many requests")
        end
      end
    end

    context "when the per-token limit is 2 per minute" do
      let(:other_token) { create(:scim_token, organization:) }

      before do
        rules = Auth::AttemptsThrottle::RULES.merge(
          scim_requests_per_token: Auth::AttemptsThrottle::Rule.new(
            limit: 2, period: 1.minute, identifier: :scim_token, retry_after: true
          )
        )
        stub_const("Auth::AttemptsThrottle::RULES", rules)
      end

      it "answers 429 with the seconds left in the window of the token" do
        freeze_time do
          2.times do
            get("/scim/v2/Users", headers:)
            expect(response.status).to eq(404)
          end

          travel(20.seconds)
          get("/scim/v2/Users", headers:)

          expect_scim_error(429, "Too many requests")
          expect(response.headers["Retry-After"]).to eq("40")
        end
      end

      it "does not throttle another token of the same organization" do
        3.times { get("/scim/v2/Users", headers:) }
        expect(response.status).to eq(429)

        get("/scim/v2/Users", headers: {"Authorization" => "Bearer #{other_token.token}"})

        expect_scim_error(404, "Resource not found")
      end
    end

    context "when a known token id has failed 30 authentications from one IP" do
      let(:wrong_secret) { {"Authorization" => "Bearer lago_scim_#{scim_token.id}_#{"a" * 43}"} }
      let(:other_token) { create(:scim_token, organization:) }

      before do
        freeze_time
        headers
        other_token
        30.times { get("/scim/v2/Users", headers: wrong_secret) }
      end

      it "answers 429 to a wrong secret on that id, with the seconds left in its window" do
        travel(1.minute) do
          _result, queries = count_scim_token_queries { get("/scim/v2/Users", headers: wrong_secret) }

          expect_scim_error(429, "Too many requests")
          expect(response.headers["Retry-After"]).to eq("540")
          expect(queries).to eq(1)
        end
      end

      it "still authenticates the right secret of that token from the same IP" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(404, "Resource not found")
      end

      it "still answers another token from the same IP" do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer #{other_token.token}"})

        expect_scim_error(404, "Resource not found")
      end

      it "still answers a malformed token from the same IP with a 401" do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"})

        expect_unauthorized
      end

      it "does not block that id from another IP" do
        get("/scim/v2/Users", headers: wrong_secret, env: {"REMOTE_ADDR" => "203.0.113.9"})

        expect_unauthorized
      end
    end

    context "when one IP has sent 30 unknown token ids" do
      def unknown_id_headers
        {"Authorization" => "Bearer lago_scim_#{SecureRandom.uuid}_#{"a" * 43}"}
      end

      before do
        freeze_time
        headers
        30.times { get("/scim/v2/Users", headers: unknown_id_headers) }
      end

      it "answers 429 to the next unknown id after its lookup, with the seconds left in the window of the IP" do
        travel(1.minute) do
          _result, queries = count_scim_token_queries { get("/scim/v2/Users", headers: unknown_id_headers) }

          expect_scim_error(429, "Too many requests")
          expect(response.headers["Retry-After"]).to eq("540")
          expect(queries).to eq(1)
        end
      end

      it "answers 429 to a malformed token from that IP without any lookup" do
        _result, queries = count_scim_token_queries do
          get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"})
        end

        expect_scim_error(429, "Too many requests")
        expect(queries).to eq(0)
      end

      it "still answers 401 to a wrong secret on a known id from that IP" do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer lago_scim_#{scim_token.id}_#{"a" * 43}"})

        expect_unauthorized
      end

      it "still answers a valid token from that IP" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(404, "Resource not found")
      end
    end

    context "when a revoked token has failed 30 authentications from one IP" do
      let(:revoked_token) { create(:scim_token, organization:) }
      let(:revoked_headers) { {"Authorization" => "Bearer #{revoked_token.token}"} }

      before do
        headers
        revoked_headers
        revoked_token.discard!
        30.times { get("/scim/v2/Users", headers: revoked_headers) }
      end

      it "counts it on its own id, so the next revoked attempt is refused" do
        get("/scim/v2/Users", headers: revoked_headers)

        expect_scim_error(429, "Too many requests")
      end

      it "does not use up the budget of the IP for other failures" do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"})
        expect_unauthorized

        get("/scim/v2/Users", headers: {"Authorization" => "Bearer lago_scim_#{SecureRandom.uuid}_#{"a" * 43}"})
        expect_unauthorized
      end

      it "still answers a valid token from that IP" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(404, "Resource not found")
      end
    end

    context "when the networks of one IPv6 /48 have sent malformed tokens" do
      before do
        rules = Auth::AttemptsThrottle::RULES.merge(
          scim_failed_auth_per_ip_block: Auth::AttemptsThrottle::Rule.new(
            limit: 4, period: 10.minutes, identifier: :ip_block, retry_after: true
          )
        )
        stub_const("Auth::AttemptsThrottle::RULES", rules)
        headers
        4.times do |n|
          get("/scim/v2/Users",
            headers: {"Authorization" => "Bearer foo"}, env: {"REMOTE_ADDR" => "2001:db8:1:#{n}::1"})
        end
      end

      it "answers 429 to another /64 of the same /48" do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"}, env: {"REMOTE_ADDR" => "2001:db8:1:9::1"})

        expect_scim_error(429, "Too many requests")
      end

      it "still answers 401 to a /64 of another /48" do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"}, env: {"REMOTE_ADDR" => "2001:db8:2::1"})

        expect_unauthorized
      end

      it "still answers a valid token from that /48" do
        get("/scim/v2/Users", headers:, env: {"REMOTE_ADDR" => "2001:db8:1:9::1"})

        expect_scim_error(404, "Resource not found")
      end
    end

    context "when one IP has sent 30 malformed tokens" do
      before do
        freeze_time
        headers
        30.times { get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"}) }
      end

      it "answers 429 to the next malformed token before any lookup, with the seconds left in the window of the IP" do
        travel(1.minute) do
          _result, queries = count_scim_token_queries do
            get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"})
          end

          expect_scim_error(429, "Too many requests")
          expect(response.headers["Retry-After"]).to eq("540")
          expect(queries).to eq(0)
        end
      end

      it "answers 429 to a request without token" do
        get("/scim/v2/Users")

        expect_scim_error(429, "Too many requests")
        expect(response.headers["Retry-After"]).to be_present
      end

      it "still answers a valid token from that IP" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(404, "Resource not found")
      end

      it "does not block another IP" do
        get("/scim/v2/Users", headers: {"Authorization" => "Bearer foo"}, env: {"REMOTE_ADDR" => "203.0.113.9"})

        expect_unauthorized
      end
    end

    it "does not count successful requests toward the failure limits" do
      wrong_secret = {"Authorization" => "Bearer lago_scim_#{scim_token.id}_#{"a" * 43}"}

      29.times { get("/scim/v2/Users", headers: wrong_secret) }
      3.times do
        get("/scim/v2/Users", headers:)
        expect(response.status).to eq(404)
      end

      get("/scim/v2/Users", headers: wrong_secret)
      expect_unauthorized

      get("/scim/v2/Users", headers: wrong_secret)
      expect_scim_error(429, "Too many requests")
    end
  end
end
