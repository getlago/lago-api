# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ScimTokensResolver do
  subject(:result) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:
    )
  end

  let(:query) do
    <<~GQL
      query {
        scimTokens {
          collection { id name lastUsedAt expiresAt createdAt }
          metadata { currentPage totalCount totalPages }
        }
      }
    GQL
  end
  let(:required_permission) { "scim:view" }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:membership) { create(:membership, organization:, roles: %i[admin]) }
  let_it_be(:newer_token) do
    create(:scim_token, organization:, name: "Newer", created_at: 1.hour.ago, last_used_at: 5.minutes.ago,
      expires_at: 1.month.from_now)
  end
  let_it_be(:older_token) { create(:scim_token, organization:, name: "Older", created_at: 1.day.ago) }

  before_all do
    create(:scim_token, organization:, name: "Revoked", deleted_at: 1.hour.ago)
    create(:scim_token, organization: create(:organization), name: "Other organization")
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "scim:view"

  context "with a member who is not an admin" do
    let(:non_admin_membership) { create(:membership, organization:, roles: %i[manager]) }

    it "returns admin_required even with the scim:view permission" do
      response = execute_graphql(
        current_user: non_admin_membership.user,
        current_organization: organization,
        current_membership: non_admin_membership,
        permissions: required_permission,
        query:
      )

      expect_forbidden_error(response)
      expect(response["errors"].first.dig("extensions", "code")).to eq("admin_required")
    end
  end

  it "returns the kept tokens of the current organization in creation order" do
    scim_tokens_response = result["data"]["scimTokens"]

    expect(scim_tokens_response["collection"]).to eq(
      [
        {
          "id" => older_token.id,
          "name" => "Older",
          "lastUsedAt" => nil,
          "expiresAt" => nil,
          "createdAt" => older_token.created_at.iso8601
        },
        {
          "id" => newer_token.id,
          "name" => "Newer",
          "lastUsedAt" => newer_token.last_used_at.iso8601,
          "expiresAt" => newer_token.expires_at.iso8601,
          "createdAt" => newer_token.created_at.iso8601
        }
      ]
    )
    expect(scim_tokens_response["metadata"]).to eq("currentPage" => 1, "totalCount" => 2, "totalPages" => 1)
  end

  context "with tokens created at the same time" do
    let(:same_time_tokens) do
      create_list(:scim_token, 2, organization:, created_at: older_token.created_at)
    end

    before { same_time_tokens }

    it "orders them by id" do
      ids = result["data"]["scimTokens"]["collection"].map { |token| token["id"] }

      expect(ids).to eq([older_token.id, *same_time_tokens.map(&:id)].sort + [newer_token.id])
    end
  end

  it "works without the scim premium integration" do
    expect(organization.scim_enabled?).to be(false)
    expect(result["errors"]).to be_nil
  end

  context "when pagination is provided" do
    let(:query) do
      <<~GQL
        query($limit: Int, $page: Int) {
          scimTokens(limit: $limit, page: $page) {
            collection { name }
            metadata { currentPage totalCount totalPages }
          }
        }
      GQL
    end

    it "returns the requested page" do
      scim_tokens_response = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {limit: 1, page: 2}
      )["data"]["scimTokens"]

      expect(scim_tokens_response["collection"]).to eq([{"name" => "Newer"}])
      expect(scim_tokens_response["metadata"]).to eq("currentPage" => 2, "totalCount" => 2, "totalPages" => 2)
    end
  end
end
