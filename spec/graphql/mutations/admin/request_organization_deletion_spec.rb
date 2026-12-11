# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Admin::RequestOrganizationDeletion do
  let(:query) do
    <<~GQL
      mutation($input: AdminRequestOrganizationDeletionInput!) {
        adminRequestOrganizationDeletion(input: $input) {
          id
          deletionRequest { status purgeAt requestedAt purgedAt failedAt lastError }
        }
      }
    GQL
  end

  let(:admin_user) { create(:user, email: "cs@getlago.com", cs_admin: true) }
  let(:organization) { create(:organization, name: "ACME Corp") }

  def request_deletion(current_user: admin_user, organization_id: organization.id, organization_name: "ACME Corp")
    input = {organizationId: organization_id, organizationName: organization_name,
             reason: "The customer asked for the deletion of their data"}
    execute_graphql(current_user:, query:, variables: {input:})
  end

  around { |example| freeze_time { example.run } }

  it "requests the deletion and returns the organization with its request", :premium do
    payload = request_deletion["data"]["adminRequestOrganizationDeletion"]

    expect(payload).to eq(
      "id" => organization.id,
      "deletionRequest" => {
        "status" => "pending",
        "purgeAt" => 90.days.from_now.iso8601,
        "requestedAt" => Time.current.iso8601,
        "purgedAt" => nil,
        "failedAt" => nil,
        "lastError" => nil
      }
    )
    expect(organization.reload).to be_pending_deletion
  end

  it "answers not found for an unknown organization", :premium do
    expect_graphql_error(result: request_deletion(organization_id: SecureRandom.uuid), message: "not_found")
  end

  it "refuses a name that does not match", :premium do
    result = request_deletion(organization_name: "acme corp")

    expect(result["errors"].first["extensions"]).to include(
      "code" => "unprocessable_entity", "details" => {"organizationName" => ["value_does_not_match"]}
    )
    expect(organization.reload).not_to be_pending_deletion
  end

  it "refuses a second request", :premium do
    request_deletion
    result = request_deletion

    expect(result["errors"].first["extensions"]).to include(
      "code" => "unprocessable_entity", "details" => {"organization" => ["value_already_exist"]}
    )
  end

  it "refuses a sandbox", :premium do
    sandbox = create(:organization, :sandbox, production_organization: organization, name: "ACME Corp")
    result = request_deletion(organization_id: sandbox.id)

    expect(result["errors"].first["extensions"]).to include("status" => 403, "code" => "sandbox_managed_by_production")
  end

  it_behaves_like "a CS admin operation" do
    subject(:response) { request_deletion(current_user:) }
  end
end
