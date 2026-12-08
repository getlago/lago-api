# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::UpdateConnectionCredentialsService do
  subject(:result) { described_class.call(integration:, credentials:) }

  let(:organization) { create(:organization) }
  let(:connection_id) { "nango-test-connection" }
  let(:connections_url) { "https://api.nango.dev/connections" }
  let(:request_headers) do
    {
      "Connection-Id" => connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => provider_config_key,
      "Content-Type" => "application/json"
    }
  end
  let(:response_status) { 200 }
  let(:response_body) { {"connection_id" => connection_id}.to_json }
  let(:log_output) { StringIO.new }

  let(:integration) { create(:anrok_integration, organization:, secrets: {connection_id:, api_key: "old-anrok-key"}.to_json) }
  let(:provider_config_key) { "anrok" }
  let(:credentials) { {api_key: "fake-new-anrok-key"} }
  let(:secret_values) { ["fake-new-anrok-key"] }
  let(:expected_body) do
    {
      provider_config_key: "anrok",
      connection_id:,
      credentials: {type: "API_KEY", apiKey: "fake-new-anrok-key"}
    }
  end

  before do
    allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))

    stub_request(:post, connections_url)
      .to_return(status: response_status, body: response_body, headers: {"Content-Type" => "application/json"})
  end

  shared_examples "a credentials update failure" do
    it "returns a third party failure with a fixed message and logs no secret" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.third_party).to eq("Nango")
      expect(result.error.error_code).to eq("connection_update_failed")
      expect(result.error.message).to eq("Nango: connection_update_failed - Nango connection credentials update failed")
      expect(WebMock).to have_requested(:post, connections_url).once

      expect(log_output.string).to include("Nango connection credentials update failed")
      expect(log_output.string).to include(organization.id)
      expect(log_output.string).to include(%("provider_config_key":"#{provider_config_key}"))
      expect(log_output.string).not_to include(connection_id)
      (secret_values + ["fake-nango-echo"]).each do |secret|
        expect(result.error.message).not_to include(secret)
        expect(log_output.string).not_to include(secret)
      end
    end
  end

  context "with an Anrok integration" do
    it "posts the new API key to the existing Nango connection once" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:post, connections_url)
        .with(body: expected_body.to_json, headers: request_headers).once
      expect(log_output.string).to be_empty
    end
  end

  context "with a NetSuite integration" do
    let(:integration) do
      create(:netsuite_integration, organization:, secrets: {connection_id:, client_secret: "old-secret"}.to_json)
    end
    let(:provider_config_key) { "netsuite-tba" }
    let(:credentials) do
      {
        account_id: "acc_98765",
        client_id: "fake-client-id",
        client_secret: "fake-client-secret",
        token_id: "fake-token-id",
        token_secret: "fake-token-secret"
      }
    end
    let(:secret_values) { %w[fake-client-id fake-client-secret fake-token-id fake-token-secret] }
    let(:expected_body) do
      {
        provider_config_key: "netsuite-tba",
        connection_id:,
        credentials: {
          type: "TBA",
          token_id: "fake-token-id",
          token_secret: "fake-token-secret",
          config_override: {client_id: "fake-client-id", client_secret: "fake-client-secret"}
        },
        connection_config: {accountId: "acc_98765"}
      }
    end

    it "posts the new TBA credentials and account id to the existing Nango connection once" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:post, connections_url)
        .with(body: expected_body.to_json, headers: request_headers).once
      expect(log_output.string).to be_empty
    end

    context "without an account id" do
      let(:credentials) { super().except(:account_id) }
      let(:expected_body) { super().except(:connection_config) }

      it "leaves the connection config of Nango unchanged" do
        expect(result).to be_success
        expect(WebMock).to have_requested(:post, connections_url)
          .with(body: expected_body.to_json, headers: request_headers).once
      end
    end

    context "when Nango returns a 401" do
      let(:response_status) { 401 }
      let(:response_body) { {"error" => "fake-nango-echo fake-token-secret"}.to_json }

      it_behaves_like "a credentials update failure"
    end
  end

  context "with an integration that has no API key or TBA credentials" do
    let(:integration) { create(:xero_integration, organization:, secrets: {connection_id:}.to_json) }

    it "raises an ArgumentError and sends nothing" do
      expect { result }.to raise_error(ArgumentError)
      expect(a_request(:post, connections_url)).not_to have_been_made
    end
  end

  context "when Nango returns a 401" do
    let(:response_status) { 401 }
    let(:response_body) { {"error" => "fake-nango-echo fake-new-anrok-key"}.to_json }

    it_behaves_like "a credentials update failure"

    it "logs the status" do
      result

      expect(log_output.string).to include('"status":"401"')
      expect(log_output.string).to include('"error":"LagoHttpClient::HttpError"')
    end
  end

  context "when Nango returns a 404" do
    let(:response_status) { 404 }
    let(:response_body) { {"error" => "fake-nango-echo not found"}.to_json }

    it_behaves_like "a credentials update failure"
  end

  context "when Nango is slow to answer" do
    before do
      stub_request(:post, connections_url).to_raise(Net::ReadTimeout)
    end

    it_behaves_like "a credentials update failure"

    it "logs the error class without a status" do
      result

      expect(log_output.string).to include('"error":"Net::ReadTimeout"')
      expect(log_output.string).not_to include('"status"')
    end
  end

  context "when sending the request times out" do
    before do
      stub_request(:post, connections_url).to_raise(Net::WriteTimeout)
    end

    it_behaves_like "a credentials update failure"

    it "logs the error class without a status" do
      result

      expect(log_output.string).to include('"error":"Net::WriteTimeout"')
      expect(log_output.string).not_to include('"status"')
    end
  end

  context "when the response cannot be parsed" do
    before do
      stub_request(:post, connections_url).to_raise(JSON::ParserError.new("fake-nango-echo"))
    end

    it_behaves_like "a credentials update failure"
  end

  [Errno::EPIPE, IOError, Net::HTTPBadResponse].each do |error_class|
    context "when the connection breaks with #{error_class}" do
      before do
        stub_request(:post, connections_url).to_raise(error_class)
      end

      it_behaves_like "a credentials update failure"
    end
  end

  context "when connecting fails" do
    before do
      stub_request(:post, connections_url).to_raise(Errno::ECONNREFUSED)
    end

    it_behaves_like "a credentials update failure"
  end

  it "builds its HTTP client with short timeouts and no retry" do
    allow(LagoHttpClient::Client).to receive(:new).and_call_original

    result

    expect(LagoHttpClient::Client).to have_received(:new)
      .with(connections_url, open_timeout: 5, read_timeout: 10, write_timeout: 10, max_retries: 0)
  end
end
