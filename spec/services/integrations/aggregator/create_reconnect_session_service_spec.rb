# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::CreateReconnectSessionService, :premium do
  subject(:result) { described_class.call(integration:) }

  let(:organization) { create(:organization, premium_integrations:) }
  let(:premium_integrations) { %w[avalara hubspot netsuite quickbooks xero] }
  let(:connection_id) { "nango-connection-id" }
  let(:integration) { build(:xero_integration, organization:, secrets: {connection_id:}.to_json) }
  let(:sessions_url) { "https://api.nango.dev/connect/sessions/reconnect" }
  let(:response_status) { 201 }
  let(:response_body) { {data: {token: "nango_reconnect_session_token", expires_at: "2026-12-14T12:30:00.000Z"}}.to_json }
  let(:log_output) { StringIO.new }

  before do
    allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))
    stub_nango_connections(tags: {"organization_id" => organization.id})
    stub_request(:post, sessions_url).to_return(status: response_status, body: response_body)
  end

  it "creates a session bound to the existing connection, re-asserting the organization tag" do
    expect(result).to be_success
    expect(result.token).to eq("nango_reconnect_session_token")
    expect(result.expires_at).to eq(Time.zone.parse("2026-12-14T12:30:00Z"))
    expect(result.provider_config_key).to eq("xero")
    expect(
      a_request(:post, sessions_url).with(
        body: {
          connection_id:,
          integration_id: "xero",
          tags: {organization_id: organization.id}
        }.to_json,
        headers: {"Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}", "Content-Type" => "application/json"}
      )
    ).to have_been_made.once
  end

  context "with a sandbox QuickBooks integration" do
    let(:integration) do
      build(
        :quickbooks_integration,
        organization:,
        secrets: {connection_id:}.to_json,
        settings: {realm_id: "1234567890", sandbox: true}
      )
    end

    it "uses the sandbox provider config key" do
      expect(result.provider_config_key).to eq("quickbooks-sandbox")
      expect(
        a_request(:post, sessions_url).with(body: hash_including("integration_id" => "quickbooks-sandbox"))
      ).to have_been_made.once
    end
  end

  context "with an integration that does not authorize through Nango" do
    let(:integration) { build(:okta_integration, organization:) }

    it "returns a validation failure without calling Nango" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(id: ["value_is_invalid"])
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when the integration is not enabled for the organization" do
    let(:premium_integrations) { %w[avalara hubspot netsuite quickbooks] }

    it "returns a forbidden failure without calling Nango" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("premium_integration_missing")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "with an integration available to every premium organization" do
    let(:integration) { build(:anrok_integration, organization:, secrets: {connection_id:}.to_json) }
    let(:premium_integrations) { [] }

    it "creates a session" do
      expect(result).to be_success
      expect(result.provider_config_key).to eq("anrok")
    end
  end

  context "without a premium license", premium: false do
    let(:integration) { build(:anrok_integration, organization:, secrets: {connection_id:}.to_json) }

    it "returns a forbidden failure without calling Nango" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("feature_unavailable")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "without integration" do
    let(:integration) { nil }

    it "returns a not found failure" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end

  context "when the integration has no connection yet" do
    let(:integration) { build(:xero_integration, organization:, secrets: {}.to_json) }

    it "returns a not found failure without calling Nango" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when the connection id is used by another organization" do
    before { create(:xero_integration, secrets: {connection_id:}.to_json) }

    it "refuses without issuing a reconnect session" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("connection_not_owned")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when the connection is tagged with another organization" do
    before { stub_nango_connections(tags: {"organization_id" => create(:organization).id}) }

    it "refuses without issuing a reconnect session" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("connection_not_owned")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when the connection is an untagged legacy connection" do
    before { stub_nango_connections(tags: {}) }

    it "claims it and still issues the reconnect session" do
      expect(result).to be_success
      expect(result.token).to eq("nango_reconnect_session_token")
      expect(a_request(:patch, %r{\Ahttps://api\.nango\.dev/connections/})).to have_been_made.once
      expect(a_request(:post, sessions_url)).to have_been_made.once
    end
  end

  context "when Nango no longer has the connection during the ownership check" do
    before do
      stub_request(:get, %r{\Ahttps://api\.nango\.dev/connections\?})
        .to_return(status: 200, body: {connections: []}.to_json, headers: {"Content-Type" => "application/json"})
    end

    it "returns a not found failure without issuing a reconnect session" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("connection_not_found")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when the ownership check cannot read the connection (e.g. a refresh-exhausted 424)" do
    before do
      stub_request(:get, %r{\Ahttps://api\.nango\.dev/connections\?})
        .to_return(status: 424, body: {error: "connection refresh exhausted"}.to_json)
    end

    it "returns a lookup failure without issuing a reconnect session" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("connection_lookup_failed")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when Nango fails" do
    let(:response_status) { 500 }
    let(:response_body) { {error: "nango_reconnect_session_token"}.to_json }

    it "returns a third party failure without the Nango body" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.error_code).to eq("reconnect_session_failed")
      expect(log_output.string).to include("Nango reconnect session creation failed")
      expect(log_output.string).not_to include("nango_reconnect_session_token")
      expect(log_output.string).not_to include(connection_id)
    end
  end

  context "when Nango answers without a token" do
    let(:response_body) { {data: {}}.to_json }

    it "returns a third party failure" do
      expect(result.error.error_code).to eq("reconnect_session_failed")
    end
  end

  context "when Nango answers with an empty body" do
    let(:response_body) { nil }

    it "returns a third party failure" do
      expect(result.error.error_code).to eq("reconnect_session_failed")
    end
  end

  context "when Nango answers with a non-hash data" do
    let(:response_body) { {data: "nope"}.to_json }

    it "returns a third party failure" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("reconnect_session_failed")
    end
  end

  context "when Nango answers with a token but no expiry" do
    let(:response_body) { {data: {token: "nango_reconnect_session_token"}}.to_json }

    it "returns the token with no expiry" do
      expect(result).to be_success
      expect(result.token).to eq("nango_reconnect_session_token")
      expect(result.expires_at).to be_nil
    end
  end

  [Net::WriteTimeout, Errno::EPIPE, IOError, Net::HTTPBadResponse].each do |error_class|
    context "when the connection breaks with #{error_class}" do
      before { stub_request(:post, sessions_url).to_raise(error_class) }

      it "returns a third party failure" do
        expect(result.error.error_code).to eq("reconnect_session_failed")
      end
    end
  end

  context "when Nango cannot be reached" do
    before { stub_request(:post, sessions_url).to_raise(Net::ReadTimeout) }

    it "returns a third party failure" do
      expect(result.error.error_code).to eq("reconnect_session_failed")
    end
  end
end
