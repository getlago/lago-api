# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Admin::RetryOrganizationDeletion do
  let(:query) do
    <<~GQL
      mutation($input: AdminRetryOrganizationDeletionInput!) {
        adminRetryOrganizationDeletion(input: $input) {
          id status purgeAt requestedAt purgedAt failedAt lastError
        }
      }
    GQL
  end

  let(:admin_user) { create(:user, email: "cs@getlago.com", cs_admin: true) }
  let(:organization) { create(:organization, deletion_requested_at: 91.days.ago) }
  let(:deletion_request) do
    create(:organization_deletion_request, organization_id: organization.id, status: :failed, purge_at: 1.day.ago,
      failed_at: 1.hour.ago, last_error: {"class" => "ActiveRecord::LockWaitTimeout"})
  end

  def retry_deletion(current_user: admin_user, deletion_request_id: deletion_request.id)
    input = {deletionRequestId: deletion_request_id, reason: "The purge failed on a lock timeout"}
    execute_graphql(current_user:, query:, variables: {input:})
  end

  around { |example| freeze_time { example.run } }

  it "sets the request back to pending and returns it", :premium do
    payload = retry_deletion["data"]["adminRetryOrganizationDeletion"]

    expect(payload).to eq(
      "id" => deletion_request.id,
      "status" => "pending",
      "purgeAt" => 1.day.ago.iso8601,
      "requestedAt" => deletion_request.created_at.iso8601,
      "purgedAt" => nil,
      "failedAt" => nil,
      "lastError" => {"class" => "ActiveRecord::LockWaitTimeout"}
    )
    expect(deletion_request.reload).to be_pending
    expect(CsAdminAuditLog.where(action: :deletion_retried).pluck(:actor_user_id, :reason))
      .to eq([[admin_user.id, "The purge failed on a lock timeout"]])
  end

  it "answers not found for an unknown request", :premium do
    expect_graphql_error(result: retry_deletion(deletion_request_id: SecureRandom.uuid), message: "not_found")
  end

  it "refuses a request that did not fail", :premium do
    deletion_request.update!(status: :purging)
    result = retry_deletion

    expect(result["errors"].first["extensions"]).to include(
      "code" => "unprocessable_entity", "details" => {"status" => ["deletion_request_not_failed"]}
    )
  end

  it_behaves_like "a CS admin operation" do
    subject(:response) { retry_deletion(current_user:) }
  end
end
