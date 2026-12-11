# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ScimTokens::Revoke do
  subject(:result) do
    execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: required_permission,
      query:,
      variables: {input: {id: scim_token.id}}
    )
  end

  let(:query) do
    <<-GQL
      mutation($input: RevokeScimTokenInput!) {
        revokeScimToken(input: $input) { id name expiresAt }
      }
    GQL
  end
  let(:required_permission) { "scim:update" }
  let(:membership) { create(:membership, roles: %i[admin]) }
  let(:scim_token) { create(:scim_token, organization: membership.organization, expires_at: 1.month.from_now) }

  include_context "with mocked security logger"

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "scim:update"

  context "with a member who is not an admin" do
    let(:membership) { create(:membership, roles: %i[manager]) }

    it "returns admin_required even with the scim:update permission and keeps the token" do
      expect_forbidden_error(result)
      expect(result["errors"].first.dig("extensions", "code")).to eq("admin_required")
      expect(scim_token.reload).to be_kept
    end
  end

  context "when the token belongs to the current organization" do
    it "discards the token" do
      expect { result }.to change { ScimToken.with_discarded.find(scim_token.id).deleted_at }.from(nil).to(Time)
    end

    it "returns the revoked token" do
      scim_token_response = result["data"]["revokeScimToken"]

      expect(scim_token_response["id"]).to eq(scim_token.id)
      expect(scim_token_response["name"]).to eq(scim_token.name)
      expect(scim_token_response["expiresAt"]).to eq(scim_token.expires_at.iso8601)
    end

    it_behaves_like "produces a security log", "scim_token.deleted" do
      before { result }
    end
  end

  context "when the token belongs to another organization" do
    let(:scim_token) { create(:scim_token, organization: create(:organization)) }

    it "returns not found and keeps the token" do
      expect_not_found(result)
      expect(scim_token.reload).to be_kept
    end

    it_behaves_like "does not produce a security log" do
      before { result }
    end
  end

  context "when the token is already revoked" do
    let(:scim_token) { create(:scim_token, organization: membership.organization, deleted_at: 1.day.ago) }

    it "returns not found" do
      expect_not_found(result)
    end

    it_behaves_like "does not produce a security log" do
      before { result }
    end
  end
end
