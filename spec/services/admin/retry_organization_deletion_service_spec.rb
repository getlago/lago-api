# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admin::RetryOrganizationDeletionService do
  subject(:result) { described_class.call(actor:, deletion_request:, reason:) }

  let(:actor) { create(:user, email: "cs@getlago.com", cs_admin: true) }
  let(:organization) { create(:organization, name: "ACME Corp", deletion_requested_at: 91.days.ago) }
  let(:last_error) { {"class" => "ActiveRecord::LockWaitTimeout"} }
  let(:deletion_request) do
    create(:organization_deletion_request, organization_id: organization.id, status:, purge_at: 1.day.ago,
      attempts: 1, started_at: 2.hours.ago, failed_at: 1.hour.ago, last_error:, deleted_counts: {"fees" => 12})
  end
  let(:status) { :failed }
  let(:reason) { "The purge failed on a lock timeout" }

  before { freeze_time }

  it "sets the request back to pending, keeps its progress and last error, and clears its failure date" do
    expect(result).to be_success
    expect(deletion_request.reload).to have_attributes(
      status: "pending",
      attempts: 1,
      deleted_counts: {"fees" => 12},
      failed_at: nil,
      last_error:
    )
  end

  context "when the purge failed on its last temporary failure in a row" do
    let(:last_error) { {"class" => "ActiveRecord::LockWaitTimeout", "temporary_failures" => 5} }

    it "keeps the last error without its count, so the retry gets the full count" do
      expect(result).to be_success
      expect(deletion_request.reload.last_error).to eq({"class" => "ActiveRecord::LockWaitTimeout"})
    end
  end

  it "audits the retry and notifies Slack once, after commit" do
    expect { result }.to have_enqueued_job_after_commit(Admin::SlackNotificationJob)

    expect(CsAdminAuditLog.pluck(:organization_id, :actor_user_id, :action, :feature_type, :feature_key, :reason))
      .to eq([[organization.id, actor.id, "deletion_retried", "organization", deletion_request.id, reason]])
  end

  context "with a sandbox" do
    let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }

    before { sandbox }

    it "audits the retry on both organizations, in one batch" do
      expect(result).to be_success

      rows = CsAdminAuditLog.where(action: :deletion_retried).pluck(:organization_id, :batch_id)
      expect(rows.map(&:first)).to match_array([organization.id, sandbox.id])
      expect(rows.map(&:last).uniq.size).to eq(1)
    end
  end

  context "without an actor, from the self-hosted rake task" do
    let(:actor) { nil }
    let(:reason) { nil }

    it "sets the request back to pending without an audit log" do
      expect { result }.not_to have_enqueued_job(Admin::SlackNotificationJob)

      expect(result).to be_success
      expect(deletion_request.reload).to be_pending
      expect(CsAdminAuditLog.count).to eq(0)
    end
  end

  context "when the request does not exist" do
    let(:deletion_request) { nil }

    it "answers not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("deletion_request_not_found")
    end
  end

  %i[pending purging purged].each do |other_status|
    context "when the request is #{other_status}" do
      let(:status) { other_status }

      it "refuses it and changes nothing" do
        expect(result.error.messages).to eq(status: ["deletion_request_not_failed"])
        expect(deletion_request.reload.status).to eq(other_status.to_s)
        expect(CsAdminAuditLog.count).to eq(0)
      end
    end
  end

  context "when the request was retried meanwhile" do
    before do
      deletion_request
      OrganizationDeletionRequest.find(deletion_request.id).update!(status: :pending)
    end

    it "reads the status under the lock and refuses it" do
      expect(result.error.messages).to eq(status: ["deletion_request_not_failed"])
    end
  end

  context "with a reason that is too short" do
    let(:reason) { "short" }

    it "refuses it and leaves the request failed" do
      expect(result.error.messages).to eq(reason: ["value_is_too_short"])
      expect(deletion_request.reload).to be_failed
    end
  end
end
