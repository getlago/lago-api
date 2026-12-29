# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Integrations::Anrok::Update, :premium do
  include_context "with mocked security logger"

  let(:required_permission) { "organization:integrations:update" }
  let(:code) { "anrok1" }
  let(:name) { "Anrok 1" }
  let(:api_key) { "123456789" }
  let(:mutation) do
    <<-GQL
      mutation($input: UpdateAnrokIntegrationInput!) {
        updateAnrokIntegration(input: $input) {
          id,
          code,
          name,
          apiKey
        }
      }
    GQL
  end
  let(:connection_id) { "nango-anrok-connection" }
  let(:connections_url) { "https://api.nango.dev/connections" }
  let(:nango_status) { 200 }
  let(:integration) do
    create(:anrok_integration, organization:, secrets: {connection_id:, api_key: "old-anrok-key"}.to_json)
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let_it_be(:membership) { create_default(:membership) }

  before do
    integration
    stub_request(:post, connections_url).to_return(status: nango_status, body: {connection_id:}.to_json)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  context "with valid input" do
    let!(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: integration.id,
            name:,
            code:,
            apiKey: api_key
          }
        }
      )
    end

    it "updates the Nango connection and the anrok integration" do
      result_data = result["data"]["updateAnrokIntegration"]

      expect(result_data["id"]).to eq(integration.id)
      expect(result_data["name"]).to eq(name)
      expect(result_data["code"]).to eq(code)
      expect(result_data["apiKey"]).to eq("••••••••…789")
      expect(WebMock).to have_requested(:post, connections_url).with(
        body: {
          provider_config_key: "anrok",
          connection_id:,
          credentials: {type: "API_KEY", apiKey: api_key},
          tags: {organization_id: integration.organization_id}
        }.to_json
      ).once

      integration.reload
      expect(integration.api_key).to eq(api_key)
      expect(integration.connection_id).to eq(connection_id)
    end

    it_behaves_like "produces a security log", "integration.updated"

    context "when Nango fails" do
      let(:nango_status) { 500 }

      it "returns a third party error and keeps the stored integration" do
        expect_graphql_error(result:, message: "third_party_error")
        expect(result["errors"].first["extensions"]["status"]).to eq(422)

        integration.reload
        expect(integration.api_key).to eq("old-anrok-key")
        expect(integration.name).to eq("Anrok Integration")
      end
    end

    context "with an obfuscated api key" do
      let(:api_key) { "••••••••…key" }

      it "keeps the stored key and makes no Nango request" do
        expect(result["data"]["updateAnrokIntegration"]["name"]).to eq(name)
        expect(WebMock).not_to have_requested(:post, connections_url)
        expect(integration.reload.api_key).to eq("old-anrok-key")
      end
    end
  end
end
