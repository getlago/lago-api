# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Anrok::UpdateService do
  include_context "with mocked security logger"

  let(:integration) do
    create(:anrok_integration, organization:, secrets: {connection_id:, api_key: "old-anrok-key"}.to_json)
  end
  let(:connection_id) { "nango-anrok-connection" }
  let(:connections_url) { "https://api.nango.dev/connections" }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  describe "#call" do
    subject(:service_call) { described_class.call(integration:, params: update_args) }

    before do
      integration
      stub_request(:post, connections_url).to_return(status: 200, body: {connection_id:}.to_json)
    end

    let(:name) { "Anrok 1" }

    let(:update_args) do
      {
        name:,
        code: "anrok1",
        api_key: "123456789"
      }
    end

    context "without premium license" do
      it "returns an error and makes no Nango request" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(WebMock).not_to have_requested(:post, connections_url)
      end
    end

    context "with premium license", :premium do
      context "with an integration of another type" do
        let(:integration) { create(:netsuite_integration, organization:) }

        it "returns a not found error and makes no Nango request" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.message).to eq("integration_not_found")
          expect(integration.reload.name).not_to eq(name)
          expect(WebMock).not_to have_requested(:post, connections_url)
        end
      end

      context "without validation errors" do
        it "updates the Nango connection then saves the new key on the same connection" do
          service_call

          expect(WebMock).to have_requested(:post, connections_url).with(
            body: {
              provider_config_key: "anrok",
              connection_id:,
              credentials: {type: "API_KEY", apiKey: "123456789"},
              tags: {organization_id: organization.id}
            }.to_json
          ).once

          integration.reload
          expect(integration.name).to eq(name)
          expect(integration.code).to eq("anrok1")
          expect(integration.api_key).to eq("123456789")
          expect(integration.connection_id).to eq(connection_id)
        end

        it "returns an integration in result object" do
          result = service_call

          expect(result.integration).to be_a(Integrations::AnrokIntegration)
        end

        it_behaves_like "produces a security log", "integration.updated" do
          before { service_call }
        end
      end

      context "with an obfuscated api key" do
        let(:update_args) { {name:, api_key: "••••••••…key"} }

        it "keeps the stored key and makes no Nango request" do
          result = service_call

          expect(result).to be_success
          expect(WebMock).not_to have_requested(:post, connections_url)
          expect(integration.reload.api_key).to eq("old-anrok-key")
          expect(integration.name).to eq(name)
        end
      end

      context "with a blank api key" do
        let(:update_args) { {name:, api_key: ""} }

        it "returns a validation error and makes no Nango request" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:api_key]).to eq(["value_is_mandatory"])
          expect(WebMock).not_to have_requested(:post, connections_url)
          expect(integration.reload.api_key).to eq("old-anrok-key")
        end
      end

      context "with the stored api key" do
        let(:update_args) { {name:, api_key: "old-anrok-key"} }

        it "makes no Nango request" do
          result = service_call

          expect(result).to be_success
          expect(WebMock).not_to have_requested(:post, connections_url)
          expect(integration.reload.api_key).to eq("old-anrok-key")
        end
      end

      context "with a name and code only update" do
        let(:update_args) { {name:, code: "anrok1"} }

        it "makes no Nango request and keeps the key" do
          result = service_call

          expect(result).to be_success
          expect(WebMock).not_to have_requested(:post, connections_url)
          integration.reload
          expect(integration.name).to eq(name)
          expect(integration.code).to eq("anrok1")
          expect(integration.api_key).to eq("old-anrok-key")
        end
      end

      context "when Nango answers with an error" do
        before { stub_request(:post, connections_url).to_return(status: 500, body: {error: "boom"}.to_json) }

        it "returns a third party failure and keeps the stored integration" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ThirdPartyFailure)
          expect(result.error.error_code).to eq("connection_update_failed")
          expect(WebMock).to have_requested(:post, connections_url).once
          integration.reload
          expect(integration.api_key).to eq("old-anrok-key")
          expect(integration.name).to eq("Anrok Integration")
        end
      end

      context "when the Nango request times out" do
        before { stub_request(:post, connections_url).to_raise(Net::ReadTimeout) }

        it "returns a third party failure and keeps the stored key" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ThirdPartyFailure)
          expect(result.error.error_code).to eq("connection_update_failed")
          expect(integration.reload.api_key).to eq("old-anrok-key")
        end
      end

      context "with validation error" do
        let(:name) { nil }

        it "returns an error and makes no Nango request" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:name]).to eq(["value_is_mandatory"])
          expect(WebMock).not_to have_requested(:post, connections_url)
          expect(integration.reload.api_key).to eq("old-anrok-key")
        end
      end

      context "with the code of another integration and a new api key" do
        before { create(:anrok_integration, organization:, code: "anrok1") }

        it "returns a validation error and makes no Nango request" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:code]).to eq(["value_already_exist"])
          expect(WebMock).not_to have_requested(:post, connections_url)
          expect(integration.reload.api_key).to eq("old-anrok-key")
        end
      end
    end
  end
end
