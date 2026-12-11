# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ScimTokens::Create do
  subject(:result) do
    execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: required_permission,
      query:,
      variables: {input: {name:, expiresAt: expires_at&.iso8601}}
    )
  end

  let(:query) do
    <<-GQL
      mutation($input: CreateScimTokenInput!) {
        createScimToken(input: $input) { id name token expiresAt lastUsedAt createdAt }
      }
    GQL
  end
  let(:required_permission) { "scim:update" }
  let(:name) { "Okta" }
  let(:expires_at) { nil }
  let(:organization) { create(:organization, premium_integrations:) }
  let(:premium_integrations) { ["scim"] }
  let(:membership) { create(:membership, organization:, roles: %i[admin]) }

  include_context "with mocked security logger"

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "scim:update"

  context "with a member who is not an admin", :premium do
    let(:membership) { create(:membership, organization:, roles: %i[manager]) }

    it "returns admin_required even with the scim:update permission" do
      expect_forbidden_error(result)
      expect(result["errors"].first.dig("extensions", "code")).to eq("admin_required")
      expect(ScimToken.count).to eq(0)
    end
  end

  context "with the scim premium integration", :premium do
    let(:expires_at) { 1.month.from_now.change(usec: 0) }

    it "creates a token of the current organization" do
      expect { result }.to change(organization.scim_tokens, :count).by(1)
    end

    it "returns the plaintext token once and stores only the digest of its secret" do
      scim_token_response = result["data"]["createScimToken"]
      scim_token = organization.scim_tokens.sole
      match = ScimToken::TOKEN_FORMAT.match(scim_token_response["token"])

      expect(match).to be_present
      expect(match[1]).to eq(scim_token.id)
      expect(scim_token.token_digest).to eq(ScimToken.digest(match[2]))
      expect(scim_token.token_digest).not_to include(match[2])
      expect(scim_token_response["id"]).to eq(scim_token.id)
      expect(scim_token_response["name"]).to eq("Okta")
      expect(scim_token_response["expiresAt"]).to eq(expires_at.iso8601)
      expect(scim_token_response["lastUsedAt"]).to be_nil
      expect(scim_token_response["createdAt"]).to eq(scim_token.created_at.iso8601)
    end

    it_behaves_like "produces a security log", "scim_token.created" do
      before { result }
    end

    context "with an expiry in the past" do
      let(:expires_at) { 1.day.ago.change(usec: 0) }

      it "returns a validation error" do
        expect_unprocessable_entity(result)
        expect(result["errors"].first.dig("extensions", "details")).to eq("expiresAt" => ["value_is_invalid"])
        expect(organization.scim_tokens).to be_empty
      end
    end

    context "without the scim premium integration" do
      let(:premium_integrations) { [] }

      it "returns a premium integration missing error" do
        expect_forbidden_error(result)
        expect(result["errors"].first.dig("extensions", "code")).to eq("premium_integration_missing")
        expect(ScimToken.count).to eq(0)
      end
    end

    context "with a sandbox organization" do
      let(:organization) { create(:organization, :sandbox, premium_integrations:) }

      it "creates a token of the sandbox organization" do
        scim_token_response = result["data"]["createScimToken"]

        expect(scim_token_response["token"]).to match(ScimToken::TOKEN_FORMAT)
        expect(organization.scim_tokens.sole.id).to eq(scim_token_response["id"])
      end
    end
  end
end
