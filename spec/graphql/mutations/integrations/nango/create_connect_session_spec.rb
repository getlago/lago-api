# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Integrations::Nango::CreateConnectSession, :premium do
  let(:required_permission) { "organization:integrations:create" }
  let(:mutation) do
    <<-GQL
      mutation($input: CreateNangoConnectSessionInput!) {
        createNangoConnectSession(input: $input) {
          token
          expiresAt
          providerConfigKey
        }
      }
    GQL
  end
  let(:input) { {integrationType: "xero"} }
  let(:sessions_url) { "https://api.nango.dev/connect/sessions" }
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

  before do
    stub_request(:post, sessions_url).to_return(
      status: 201,
      body: {data: {token: "nango_connect_session_token", expires_at: "2026-12-14T12:30:00.000Z"}}.to_json
    )
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:create"

  it "returns a session token bound to the current organization" do
    data = result["data"]["createNangoConnectSession"]

    expect(data["token"]).to eq("nango_connect_session_token")
    expect(data["expiresAt"]).to eq("2026-12-14T12:30:00Z")
    expect(data["providerConfigKey"]).to eq("xero")
    expect(
      a_request(:post, sessions_url).with(
        body: {tags: {organization_id: membership.organization.id}, allowed_integrations: ["xero"]}.to_json
      )
    ).to have_been_made.once
  end

  context "with a sandbox QuickBooks integration" do
    let(:input) { {integrationType: "quickbooks", sandbox: true} }

    it "returns the sandbox provider config key" do
      expect(result["data"]["createNangoConnectSession"]["providerConfigKey"]).to eq("quickbooks-sandbox")
    end
  end

  context "when the integration is not enabled for the organization" do
    let(:input) { {integrationType: "hubspot"} }

    it "returns a forbidden error" do
      expect_graphql_error(result:, message: "premium_integration_missing")
    end
  end

  context "with an integration that does not authorize through Nango" do
    let(:input) { {integrationType: "okta"} }

    it "returns a validation error" do
      expect_unprocessable_entity(result, details: {integrationType: ["value_is_invalid"]})
      expect(a_request(:post, sessions_url)).not_to have_been_made
    end
  end

  context "when Nango gives no session" do
    before { stub_request(:post, sessions_url).to_return(status: 500, body: "") }

    it "returns a third party error" do
      expect_graphql_error(
        result:,
        message: "third_party_error",
        details: {error: "Nango: connect_session_failed - Nango connect session creation failed"}
      )
    end
  end
end
