# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::CreateConnectSessionService, :premium do
  subject(:result) { described_class.call(organization:, integration_type:, sandbox:) }

  let(:organization) { create(:organization, premium_integrations:) }
  let(:premium_integrations) { %w[avalara hubspot netsuite quickbooks xero] }
  let(:integration_type) { "hubspot" }
  let(:sandbox) { false }
  let(:sessions_url) { "https://api.nango.dev/connect/sessions" }
  let(:response_status) { 201 }
  let(:response_body) { {data: {token: "nango_connect_session_token", expires_at: "2026-12-14T12:30:00.000Z"}}.to_json }
  let(:log_output) { StringIO.new }

  before do
    allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))
    stub_request(:post, sessions_url).to_return(status: response_status, body: response_body)
  end

  it "creates a session tagged with the organization, limited to the provider" do
    expect(result).to be_success
    expect(result.token).to eq("nango_connect_session_token")
    expect(result.expires_at).to eq(Time.zone.parse("2026-12-14T12:30:00Z"))
    expect(result.provider_config_key).to eq("hubspot")
    expect(
      a_request(:post, sessions_url).with(
        body: {tags: {organization_id: organization.id}, allowed_integrations: ["hubspot"]}.to_json,
        headers: {"Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}", "Content-Type" => "application/json"}
      )
    ).to have_been_made.once
  end

  context "with a sandbox QuickBooks integration" do
    let(:integration_type) { "quickbooks" }
    let(:sandbox) { true }

    it "uses the sandbox provider config key" do
      expect(result.provider_config_key).to eq("quickbooks-sandbox")
      expect(
        a_request(:post, sessions_url).with(body: hash_including("allowed_integrations" => ["quickbooks-sandbox"]))
      ).to have_been_made.once
    end
  end

  context "with sandbox on another integration" do
    let(:integration_type) { "netsuite" }
    let(:sandbox) { true }

    it "ignores it" do
      expect(result.provider_config_key).to eq("netsuite-tba")
    end
  end

  context "with an Avalara integration outside production" do
    let(:integration_type) { "avalara" }

    it "uses the sandbox provider config key, like the aggregator calls" do
      expect(result.provider_config_key).to eq("avalara-sandbox")
    end
  end

  context "with an integration that does not authorize through Nango" do
    let(:integration_type) { "salesforce" }

    it "returns a validation failure without calling Nango" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(integration_type: ["value_is_invalid"])
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when the integration is not enabled for the organization" do
    let(:premium_integrations) { %w[avalara netsuite quickbooks xero] }

    it "returns a forbidden failure without calling Nango" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("premium_integration_missing")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "with an integration available to every premium organization" do
    let(:integration_type) { "anrok" }
    let(:premium_integrations) { [] }

    it "creates a session" do
      expect(result).to be_success
      expect(result.provider_config_key).to eq("anrok")
    end
  end

  context "without a premium license", premium: false do
    let(:integration_type) { "anrok" }

    it "returns a forbidden failure without calling Nango" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("feature_unavailable")
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "without organization" do
    let(:organization) { nil }

    it "returns a not found failure" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end

  context "when Nango fails" do
    let(:response_status) { 500 }
    let(:response_body) { {error: "nango_connect_session_token"}.to_json }

    it "returns a third party failure without the Nango body" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.error_code).to eq("connect_session_failed")
      expect(log_output.string).to include("Nango connect session creation failed")
      expect(log_output.string).not_to include("nango_connect_session_token")
    end
  end

  context "when Nango answers without a token" do
    let(:response_body) { {data: {}}.to_json }

    it "returns a third party failure" do
      expect(result.error.error_code).to eq("connect_session_failed")
    end
  end

  context "when Nango answers with an empty body" do
    let(:response_body) { nil }

    it "returns a third party failure" do
      expect(result.error.error_code).to eq("connect_session_failed")
    end
  end

  [Net::WriteTimeout, Errno::EPIPE, IOError, Net::HTTPBadResponse].each do |error_class|
    context "when the connection breaks with #{error_class}" do
      before { stub_request(:post, sessions_url).to_raise(error_class) }

      it "returns a third party failure" do
        expect(result.error.error_code).to eq("connect_session_failed")
      end
    end
  end

  context "when Nango cannot be reached" do
    before { stub_request(:post, sessions_url).to_raise(Net::ReadTimeout) }

    it "returns a third party failure" do
      expect(result.error.error_code).to eq("connect_session_failed")
    end
  end
end
