# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Integrations::Nango::CreateReconnectSession, :premium do
  let(:required_permission) { "organization:integrations:update" }
  let(:mutation) do
    <<-GQL
      mutation($input: CreateNangoReconnectSessionInput!) {
        createNangoReconnectSession(input: $input) {
          token
          expiresAt
          providerConfigKey
        }
      }
    GQL
  end
  let(:input) { {id: integration.id} }
  let(:sessions_url) { "https://api.nango.dev/connect/sessions/reconnect" }
  let(:result) do
    execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let_it_be(:organization) { create(:organization, premium_integrations: %w[quickbooks xero]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:integration) do
    create(:xero_integration, organization:, secrets: {connection_id: "xero-connection-id"}.to_json)
  end

  before do
    stub_nango_connections(tags: {"organization_id" => organization.id})
    stub_request(:post, sessions_url).to_return(
      status: 201,
      body: {data: {token: "nango_reconnect_session_token", expires_at: "2026-12-14T12:30:00.000Z"}}.to_json
    )
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "returns a session token bound to the existing connection of the organization" do
    data = result["data"]["createNangoReconnectSession"]

    expect(data["token"]).to eq("nango_reconnect_session_token")
    expect(data["expiresAt"]).to eq("2026-12-14T12:30:00Z")
    expect(data["providerConfigKey"]).to eq("xero")
    expect(
      a_request(:post, sessions_url).with(
        body: {
          connection_id: "xero-connection-id",
          integration_id: "xero",
          tags: {organization_id: organization.id}
        }.to_json
      )
    ).to have_been_made.once
  end

  context "when the integration belongs to another organization" do
    let_it_be(:other_integration) do
      create(:xero_integration, secrets: {connection_id: "xero-connection-id"}.to_json)
    end
    let(:input) { {id: other_integration.id} }

    it "does not create a session and returns a not found error" do
      expect_not_found(result)
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when the integration is not enabled for the organization" do
    let_it_be(:integration) do
      create(:hubspot_integration, organization:, secrets: {connection_id: "hubspot-connection-id"}.to_json)
    end

    it "returns a forbidden error" do
      expect_graphql_error(result:, message: "premium_integration_missing")
    end
  end

  context "with an integration that does not authorize through Nango" do
    let_it_be(:integration) { create(:okta_integration, organization:) }

    it "returns a validation error" do
      expect_unprocessable_entity(result, details: {id: ["value_is_invalid"]})
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when Nango gives no session" do
    before { stub_request(:post, sessions_url).to_return(status: 500, body: "") }

    it "returns a third party error" do
      expect_graphql_error(
        result:,
        message: "third_party_error",
        details: {error: "Nango: reconnect_session_failed - Nango reconnect session creation failed"}
      )
    end
  end
end
