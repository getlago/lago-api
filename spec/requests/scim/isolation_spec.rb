# frozen_string_literal: true

require "rails_helper"

# The parsing and the scrubbing of SCIM requests stop at /scim/v2: the other APIs read and log theirs as before.
RSpec.describe "SCIM isolation", type: :request do # rubocop:disable RSpec/DescribeClass
  let(:organization) { create(:organization) }
  let(:api_key) { {"Authorization" => "Bearer #{organization.api_keys.first.value}"} }
  let(:payloads) { [] }

  # In CI the Rails logger itself drops every line.
  def request_line
    messages = []
    logger = Logger.new(StringIO.new, level: :debug, formatter: ->(_severity, _time, _program, message) { messages << message.to_s })
    Rails.logger.broadcast_to(logger)
    recorder = ->(*, payload) { payloads << payload }
    ActiveSupport::Notifications.subscribed(recorder, "process_action.action_controller") { yield }
    messages.select { it.start_with?("{") }.map { JSON.parse(it) }.find { it.key?("controller") }
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  # Production answers an error raised before the controller this way, where the specs raise it.
  def with_production_errors
    env_config = Rails.application.env_config
    detailed = env_config["action_dispatch.show_detailed_exceptions"]
    env_config["action_dispatch.show_detailed_exceptions"] = false
    yield
  ensure
    env_config["action_dispatch.show_detailed_exceptions"] = detailed
  end

  shared_examples "an API that SCIM does not change" do
    it "logs the params and the path of a JSON request" do
      line = request_line { post(path, params: body.to_json, headers: headers.merge("Content-Type" => "application/json")) }

      expect(response.status).to eq(200)
      expect(line).to include(
        "path" => path.split("?").first, "status" => 200, "params" => path_and_query_params.merge(body.deep_stringify_keys)
      )
      expect(line).not_to have_key("scim_token_id")
      expect(payloads.sole[:path]).to eq(path)
    end

    it "does not parse an application/scim+json body" do
      line = request_line do
        post(path, params: body.to_json, headers: headers.merge("Content-Type" => "application/scim+json"))
      end

      expect([response.status, response.body]).to eq(unparsed_answer)
      expect(line).to include("status" => unparsed_answer.first, "params" => path_and_query_params)
    end

    it "answers malformed JSON with the empty 400 of Rails" do
      with_production_errors do
        post(path, params: '{"foo', headers: headers.merge("Content-Type" => "application/json"))
      end

      expect([response.status, response.media_type, response.body]).to eq([400, "text/html", ""])
    end
  end

  describe "REST API" do
    let(:path) { "/api/v1/customers?foo=bar" }
    let(:headers) { api_key }
    let(:body) { {customer: {external_id: "cust_1"}} }
    let(:path_and_query_params) { {"foo" => "bar"} }
    let(:unparsed_answer) do
      [400, {status: 400, error: "BadRequest: param is missing or the value is empty or invalid: customer"}.to_json]
    end

    it_behaves_like "an API that SCIM does not change"
  end

  describe "GraphQL" do
    let(:path) { "/graphql?foo=bar" }
    let(:headers) { {} }
    let(:body) { {query: "{ __typename }"} }
    let(:path_and_query_params) { {"foo" => "bar"} }
    let(:unparsed_answer) { [200, {errors: [{message: "No query string was present"}]}.to_json] }

    it_behaves_like "an API that SCIM does not change"
  end

  describe "incoming webhooks" do
    let(:path) { "/webhooks/stripe/#{organization.id}?code=stripe_1" }
    let(:headers) { {"HTTP_STRIPE_SIGNATURE" => "signature"} }
    let(:body) { {id: "evt_1", type: "payment_intent.succeeded"} }
    let(:path_and_query_params) { {"organization_id" => organization.id, "code" => "stripe_1"} }
    # The controller reads the raw body, so only the logged params show that Rails did not parse it.
    let(:unparsed_answer) { [200, ""] }

    before { allow(InboundWebhooks::CreateService).to receive(:call).and_return(InboundWebhooks::CreateService::Result.new) }

    it_behaves_like "an API that SCIM does not change"
  end

  describe "unknown SCIM path", :premium do
    let(:organization) { create(:organization, premium_integrations: ["scim"]) }
    let(:scim_token) { create(:scim_token, organization:) }

    it "reaches the catch-all" do
      get("/scim/v2/Unknown/foo", headers: {"Authorization" => "Bearer #{scim_token.token}"})

      expect(response.status).to eq(404)
      expect(response.media_type).to eq("application/scim+json")
      expect(json).to eq(
        schemas: ["urn:ietf:params:scim:api:messages:2.0:Error"], status: "404", detail: "Resource not found"
      )
    end
  end

  # The router refuses it while it sets the path parameters, so the SCIM controller never runs.
  describe "SCIM path with an invalid UTF-8 byte", :premium do
    let(:organization) { create(:organization, premium_integrations: ["scim"]) }
    let(:scim_token) { create(:scim_token, organization:) }

    it "gets the empty 400 of Rails, with or without a valid token" do
      [{"Authorization" => "Bearer #{scim_token.token}"}, {}].each do |headers|
        with_production_errors { get("/scim/v2/Users/foo%ff", headers:) }

        expect([response.status, response.media_type, response.body]).to eq([400, "text/html", ""])
      end
    end
  end
end
