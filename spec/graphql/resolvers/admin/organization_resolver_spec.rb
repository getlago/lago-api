# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Admin::OrganizationResolver do
  let(:query) do
    <<~GQL
      query($organizationId: ID!) {
        adminOrganization(organizationId: $organizationId) {
          id name email premiumIntegrations featureFlags createdAt
        }
      }
    GQL
  end

  let(:admin_user) { create(:user, email: "cs@getlago.com", cs_admin: true) }
  let(:organization) { create(:organization, name: "ACME Corp", premium_integrations: ["okta"]) }

  def fetch(organization_id: organization.id, current_user: admin_user)
    execute_graphql(current_user:, query:, variables: {organizationId: organization_id})
  end

  it "returns the organization", :premium do
    result = fetch

    expect(result["data"]["adminOrganization"]).to include(
      "id" => organization.id,
      "name" => "ACME Corp",
      "premiumIntegrations" => ["okta"]
    )
  end

  describe "deactivation details", :premium do
    let(:query) do
      <<~GQL
        query($organizationId: ID!) {
          adminOrganization(organizationId: $organizationId) {
            activationStatus deactivationReason deactivationNote deactivatedAt deactivatedByEmail
          }
        }
      GQL
    end

    let(:organization) do
      create(:organization, :deactivated, deactivation_note: "Unpaid since October", deactivated_by_user: admin_user)
    end

    context "with self-serve enabled" do
      include_context "with self-serve enabled"

      it "returns them" do
        expect(fetch["data"]["adminOrganization"]).to include(
          "activationStatus" => "deactivated",
          "deactivationReason" => "payment_overdue",
          "deactivationNote" => "Unpaid since October",
          "deactivatedAt" => organization.deactivated_at.iso8601,
          "deactivatedByEmail" => "cs@getlago.com"
        )
      end
    end

    context "with self-serve disabled" do
      it "returns none, as the organization reads active" do
        expect(fetch["data"]["adminOrganization"]).to eq(
          "activationStatus" => "active",
          "deactivationReason" => nil,
          "deactivationNote" => nil,
          "deactivatedAt" => nil,
          "deactivatedByEmail" => nil
        )
      end
    end
  end

  it "returns nothing when the organization does not exist", :premium do
    result = fetch(organization_id: SecureRandom.uuid)

    expect(result["data"]["adminOrganization"]).to be_nil
  end

  it_behaves_like "a CS admin operation" do
    subject(:response) { fetch(current_user:) }
  end
end
