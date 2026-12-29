# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Admin::ReactivateOrganization do
  include_context "with self-serve enabled"

  let(:query) do
    <<~GQL
      mutation($input: AdminReactivateOrganizationInput!) {
        adminReactivateOrganization(input: $input) {
          id activationStatus deactivationReason deactivationNote deactivatedAt deactivatedByEmail
        }
      }
    GQL
  end

  let(:admin_user) { create(:user, email: "cs@getlago.com", cs_admin: true) }
  let(:organization) { create(:organization, :deactivated, deactivated_by_user: admin_user) }

  before { allow(ApiKeys::CacheService).to receive(:expire_all_cache) }

  def reactivate(current_user: admin_user, organization_id: organization.id, note: "Bill paid")
    execute_graphql(current_user:, query:, variables: {input: {organizationId: organization_id, note:}})
  end

  it "reactivates the organization and tells the CS Slack channel", :premium do
    payload = reactivate["data"]["adminReactivateOrganization"]

    expect(payload).to eq(
      "id" => organization.id,
      "activationStatus" => "active",
      "deactivationReason" => nil,
      "deactivationNote" => nil,
      "deactivatedAt" => nil,
      "deactivatedByEmail" => nil
    )
    expect(CsAdminAuditLog.sole).to have_attributes(action: "org_reactivated", reason: "Reactivated: Bill paid")
    expect(Admin::SlackNotificationJob).to have_been_enqueued.with(CsAdminAuditLog.sole.id)
  end

  it "refuses a blank note", :premium do
    result = reactivate(note: " ")

    expect(result["errors"].first["extensions"]).to include("code" => "unprocessable_entity", "details" => {"note" => ["value_is_mandatory"]})
    expect(organization.reload).to be_deactivated
  end

  context "with an organization that is not deactivated", :premium do
    let(:organization) { create(:organization) }

    it "refuses it" do
      result = reactivate

      expect(result["errors"].first["extensions"]).to include("status" => 403, "code" => "organization_not_deactivated")
    end
  end

  context "with a CS admin", :premium do
    subject(:result) { reactivate }

    it_behaves_like "a self-serve entry point"
  end

  context "with a user who is not a CS admin", :premium do
    let(:user) { create(:user) }

    it "refuses them" do
      expect(reactivate(current_user: user)["errors"].first["extensions"]["code"]).to eq("unauthorized")
      expect(organization.reload).to be_deactivated
    end

    context "when self-serve is off" do
      let(:self_serve_env) { {"LAGO_SELF_SERVE_ENABLED" => "false"} }

      it "refuses them as unauthorized" do
        expect(reactivate(current_user: user)["errors"].first["extensions"]["code"]).to eq("unauthorized")
      end
    end
  end

  it_behaves_like "a CS admin operation" do
    subject(:response) { reactivate(current_user:) }
  end
end
