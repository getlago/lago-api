# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Integrations::Netsuite::Update, :premium do
  include_context "with mocked security logger"

  let(:required_permission) { "organization:integrations:update" }
  let(:code) { "netsuite1" }
  let(:name) { "Netsuite 1" }
  let(:script_endpoint_url) { Faker::Internet.url }
  let(:mutation) do
    <<-GQL
      mutation($input: UpdateNetsuiteIntegrationInput!) {
        updateNetsuiteIntegration(input: $input) {
          id,
          code,
          name,
          clientId,
          clientSecret,
          syncInvoices,
          syncCreditNotes,
          syncPayments,
          scriptEndpointUrl
        }
      }
    GQL
  end
  let(:integration) { create(:netsuite_integration, organization:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let_it_be(:membership, refind: true) { create_default(:membership) }

  before do
    integration
    membership.organization.update!(premium_integrations: ["netsuite"])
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
            scriptEndpointUrl: script_endpoint_url
          }
        }
      )
    end

    it "updates a netsuite integration" do
      result_data = result["data"]["updateNetsuiteIntegration"]

      expect(result_data["name"]).to eq(name)
      expect(result_data["code"]).to eq(code)
      expect(result_data["scriptEndpointUrl"]).to eq(script_endpoint_url)
    end

    it_behaves_like "produces a security log", "integration.updated"
  end

  context "with credentials" do
    let(:connections_url) { "https://api.nango.dev/connections" }
    let(:masked) { "#{Types::ObfuscatedStringType::PREFIX}xyz" }
    let(:nango_status) { 200 }
    let(:integration) do
      create(
        :netsuite_integration,
        organization:,
        secrets: {connection_id: "nango-connection", client_secret: "old-client-secret", token_secret: "old-token-secret"}.to_json,
        settings: {
          account_id: "acc_12345",
          client_id: "cli_12345",
          token_id: "old-token-id",
          script_endpoint_url: "https://example.com/old",
          legacy_script: false
        }
      )
    end
    let(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {id: integration.id, **input}}
      )
    end

    before do
      stub_request(:post, connections_url)
        .to_return(status: nango_status, body: {connection_id: "nango-connection"}.to_json, headers: {"Content-Type" => "application/json"})
    end

    context "with a new token pair" do
      let(:input) { {tokenId: "new-token-id", tokenSecret: "new-token-secret"} }

      it "rotates the TBA credentials in Nango, then saves them on the same connection" do
        expect(result["data"]["updateNetsuiteIntegration"]["id"]).to eq(integration.id)
        expect(WebMock).to have_requested(:post, connections_url).with(
          body: {
            provider_config_key: "netsuite-tba",
            connection_id: "nango-connection",
            credentials: {
              type: "TBA",
              token_id: "new-token-id",
              token_secret: "new-token-secret",
              config_override: {client_id: "cli_12345", client_secret: "old-client-secret"}
            },
            tags: {organization_id: integration.organization_id},
            connection_config: {accountId: "acc_12345"}
          }.to_json
        ).once

        expect(integration.reload).to have_attributes(
          connection_id: "nango-connection",
          token_id: "new-token-id",
          token_secret: "new-token-secret",
          client_secret: "old-client-secret"
        )
      end
    end

    context "with the current lago-front payload" do
      let(:input) do
        {
          name: "Renamed",
          code: integration.code,
          scriptEndpointUrl: "https://example.com/old",
          accountId: "acc_12345",
          clientId: "cli_12345",
          clientSecret: masked,
          tokenId: "old-token-id",
          tokenSecret: masked,
          connectionId: "nango-connection",
          syncInvoices: true
        }
      end

      it "saves the name without calling Nango" do
        expect(result["data"]["updateNetsuiteIntegration"]["name"]).to eq("Renamed")
        expect(WebMock).not_to have_requested(:post, connections_url)
        expect(integration.reload).to have_attributes(
          name: "Renamed",
          token_id: "old-token-id",
          token_secret: "old-token-secret",
          client_secret: "old-client-secret"
        )
      end
    end

    context "with a new token id without a token secret" do
      let(:input) { {tokenId: "new-token-id"} }

      it "returns a validation error without calling Nango" do
        expect_graphql_error(result:, message: "unprocessable_entity", details: {tokenSecret: ["value_is_mandatory"]})
        expect(WebMock).not_to have_requested(:post, connections_url)
        expect(integration.reload.token_id).to eq("old-token-id")
      end
    end

    context "when Nango fails" do
      let(:nango_status) { 500 }
      let(:input) { {name: "Renamed", clientSecret: "new-client-secret"} }

      it "returns a third party error and changes nothing" do
        expect_graphql_error(
          result:,
          message: "third_party_error",
          details: {error: "Nango: connection_update_failed - Nango connection credentials update failed"}
        )
        expect(integration.reload).to have_attributes(name: "Accounting integration 1", client_secret: "old-client-secret")
      end
    end
  end
end
