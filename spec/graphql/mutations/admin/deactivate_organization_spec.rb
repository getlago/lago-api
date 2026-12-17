# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Admin::DeactivateOrganization do
  include_context "with self-serve enabled"

  let(:query) do
    <<~GQL
      mutation($input: AdminDeactivateOrganizationInput!) {
        adminDeactivateOrganization(input: $input) {
          id activationStatus deactivationReason deactivationNote deactivatedAt deactivatedByEmail
        }
      }
    GQL
  end

  let(:admin_user) { create(:user, email: "cs@getlago.com", cs_admin: true) }
  let(:organization) { create(:organization, :self_serve) }

  before { allow(ApiKeys::CacheService).to receive(:expire_all_cache) }

  def deactivate(current_user: admin_user, organization_id: organization.id, reason: "payment_overdue", note: nil)
    execute_graphql(current_user:, query:, variables: {input: {organizationId: organization_id, reason:, note:}})
  end

  it "deactivates the organization and tells the CS Slack channel", :premium do
    freeze_time do
      payload = deactivate(note: "Unpaid since October")["data"]["adminDeactivateOrganization"]

      expect(payload).to eq(
        "id" => organization.id,
        "activationStatus" => "deactivated",
        "deactivationReason" => "payment_overdue",
        "deactivationNote" => "Unpaid since October",
        "deactivatedAt" => Time.current.iso8601,
        "deactivatedByEmail" => "cs@getlago.com"
      )
    end
    expect(CsAdminAuditLog.sole).to have_attributes(
      action: "org_deactivated", reason: "Deactivated (payment overdue): Unpaid since October"
    )
    expect(Admin::SlackNotificationJob).to have_been_enqueued.with(CsAdminAuditLog.sole.id)
  end

  context "with a sales-led organization", :premium do
    let(:organization) { create(:organization) }

    it "deactivates it" do
      payload = deactivate(reason: "fraud")["data"]["adminDeactivateOrganization"]

      expect(payload).to include("activationStatus" => "deactivated", "deactivationReason" => "fraud")
    end
  end

  it "refuses the other reason without a note", :premium do
    result = deactivate(reason: "other")

    expect(result["errors"].first["extensions"]).to include("code" => "unprocessable_entity", "details" => {"note" => ["value_is_mandatory"]})
    expect(organization.reload).not_to be_deactivated
  end

  context "with a sandbox", :premium do
    let(:organization) { create(:organization, :sandbox) }

    it "refuses it" do
      result = deactivate

      expect(result["errors"].first["extensions"]).to include("status" => 403, "code" => "sandbox_cannot_be_deactivated")
    end
  end

  it "answers not found for an unknown id", :premium do
    expect(deactivate(organization_id: SecureRandom.uuid)["errors"].first["extensions"]["code"]).to eq("not_found")
  end

  context "with a CS admin", :premium do
    subject(:result) { deactivate }

    it_behaves_like "a self-serve entry point"
  end

  context "with an admin of the organization who is not a CS admin", :premium do
    let(:member) { create(:membership, organization:, roles: %i[admin]).user }

    it "refuses them" do
      expect(deactivate(current_user: member)["errors"].first["extensions"]["code"]).to eq("unauthorized")
      expect(organization.reload).not_to be_deactivated
      expect(CsAdminAuditLog.count).to eq(0)
    end
  end

  context "when self-serve is off", :premium do
    let(:self_serve_env) { {"LAGO_SELF_SERVE_ENABLED" => "false"} }
    let(:user) { create(:user) }

    it "refuses a user who is not a CS admin as unauthorized" do
      expect(deactivate(current_user: user)["errors"].first["extensions"]["code"]).to eq("unauthorized")
    end
  end

  it_behaves_like "a CS admin operation" do
    subject(:response) { deactivate(current_user:) }
  end
end
