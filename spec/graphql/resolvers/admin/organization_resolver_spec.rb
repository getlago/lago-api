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

  describe "deletion request", :premium do
    let(:query) do
      <<~GQL
        query($organizationId: ID!) {
          adminOrganization(organizationId: $organizationId) {
            deletionRequest { id status purgeAt requestedAt purgedAt failedAt lastError }
          }
        }
      GQL
    end

    let(:requested_at) { Time.zone.parse("2026-12-01T10:00:00Z") }
    let(:failed_at) { Time.zone.parse("2027-03-01T11:00:00Z") }
    let(:deletion_request) do
      create(:organization_deletion_request, organization_id: organization.id, status: :failed,
        created_at: requested_at, purge_at: requested_at + 90.days, failed_at:,
        last_error: {"class" => "ActiveRecord::InvalidForeignKey", "table" => "fees"})
    end
    let(:expected_request) do
      {
        "id" => deletion_request.id,
        "status" => "failed",
        "purgeAt" => "2027-03-01T10:00:00Z",
        "requestedAt" => "2026-12-01T10:00:00Z",
        "purgedAt" => nil,
        "failedAt" => "2027-03-01T11:00:00Z",
        "lastError" => {"class" => "ActiveRecord::InvalidForeignKey", "table" => "fees"}
      }
    end

    it "returns the organization's request" do
      deletion_request

      expect(fetch["data"]["adminOrganization"]["deletionRequest"]).to eq(expected_request)
    end

    it "returns the production's request for its sandbox" do
      deletion_request
      sandbox = create(:organization, :sandbox, production_organization: organization)

      expect(fetch(organization_id: sandbox.id)["data"]["adminOrganization"]["deletionRequest"]).to eq(expected_request)
    end

    it "returns nothing without a request" do
      create(:organization_deletion_request)

      expect(fetch["data"]["adminOrganization"]["deletionRequest"]).to be_nil
    end
  end

  it_behaves_like "a CS admin operation" do
    subject(:response) { fetch(current_user:) }
  end
end
