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

  def expect_scim_error(status, detail)
    expect(response.status).to eq(status)
    expect(response.media_type).to eq("application/scim+json")
    expect(json).to eq(schemas: error_schema, status: status.to_s, detail:)
  end

  def expect_unauthorized
    expect_scim_error(401, "Unauthorized")
    expect(response.headers["WWW-Authenticate"]).to eq("Bearer")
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
  end

  describe "authorization" do
    context "when the organization has no scim premium integration", :premium do
      let(:organization) { create(:organization, premium_integrations: []) }

      it "answers 403 without recording a use of the token" do
        get("/scim/v2/Users", headers:)

        expect_scim_error(403, "Forbidden")
        expect(scim_token.reload.last_used_at).to be_nil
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
      post("/scim/v2/Groups/abc", headers:, params: {displayName: "Admins"}.to_json)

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
