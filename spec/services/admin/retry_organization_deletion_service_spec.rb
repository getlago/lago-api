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

    context "when the purge meets a temporary error again" do
      before { allow(Organizations::PurgeService).to receive(:call!).and_raise(ActiveRecord::LockWaitTimeout) }

      it "counts it as the first of a new run, and keeps the request going" do
        expect(result).to be_success

        purge = OrganizationDeletionRequests::PurgeService.call(deletion_request: deletion_request.reload)

        expect(purge.resume).to be(false)
        expect(deletion_request.reload).not_to be_failed
        expect(deletion_request.last_error).to eq("class" => "ActiveRecord::LockWaitTimeout", "temporary_failures" => 1)
      end
    end
  end

  it "audits the retry and notifies Slack once, after commit" do
    expect { result }.to have_enqueued_job_after_commit(Admin::SlackNotificationJob).with(kind_of(String)).exactly(:once)

    audit_log = CsAdminAuditLog.sole
    expect(Admin::SlackNotificationJob).to have_been_enqueued.with(audit_log.id)
    expect(audit_log).to have_attributes(
      organization_id: organization.id,
      actor_user_id: actor.id,
      actor_email: "cs@getlago.com",
      action: "deletion_retried",
      feature_type: "organization",
      feature_key: deletion_request.id,
      before_value: false,
      after_value: true,
      reason:
    )
  end

  context "with a sandbox" do
    let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }

    before { sandbox }

    it "audits the retry on both organizations, in one batch, and notifies Slack once, for the production" do
      expect { result }.to have_enqueued_job_after_commit(Admin::SlackNotificationJob).with(kind_of(String)).exactly(:once)

      rows = CsAdminAuditLog.where(action: :deletion_retried).pluck(:organization_id, :batch_id)
      expect(rows.map(&:first)).to match_array([organization.id, sandbox.id])
      expect(rows.map(&:last).uniq.size).to eq(1)
      expect(Admin::SlackNotificationJob).to have_been_enqueued.with(CsAdminAuditLog.find_by!(organization:).id)
    end
  end

  context "when the request does not exist" do
    let(:deletion_request) { nil }

    it "answers not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("deletion_request_not_found")
    end
  end

  context "when the production organization no longer exists" do
    let(:deletion_request) do
      create(:organization_deletion_request, organization_id: SecureRandom.uuid, status: :failed, purge_at: 1.day.ago,
        failed_at: 1.hour.ago, last_error:)
    end

    it "refuses the retry, as the purge would fail again and nothing could audit it" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("organization_not_found")
      expect(deletion_request.reload).to be_failed
      expect(CsAdminAuditLog.count).to eq(0)
      expect(Admin::SlackNotificationJob).not_to have_been_enqueued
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

  context "when an invoice still holds the purge" do
    before { create(:invoice, organization:, status: :generating) }

    context "when the hold has passed its limit" do
      let(:deletion_request) do
        create(:organization_deletion_request, organization_id: organization.id, status: :failed, purge_at: 8.days.ago,
          failed_at: 1.hour.ago, last_error: {"reason" => "invoice_generating"})
      end

      it "refuses the retry, as the request would fail again within the hour" do
        expect(result.error.messages).to eq(status: ["deletion_request_on_hold"])
        expect(deletion_request.reload).to be_failed
        expect(CsAdminAuditLog.count).to eq(0)
      end
    end

    context "when the hold is within its limit" do
      it "sets the request back to pending: the clock holds it until the invoice is settled" do
        expect(result).to be_success
        expect(deletion_request.reload).to be_pending
      end
    end
  end

  context "when a payment holds the purge past the limit of the other reasons" do
    let(:deletion_request) do
      create(:organization_deletion_request, organization_id: organization.id, status: :failed, purge_at: 8.days.ago,
        failed_at: 1.hour.ago, last_error: {"reason" => "payment_pending"})
    end

    before { create(:payment, organization:, payable_payment_status: :processing) }

    it "sets the request back to pending: the payment has more time to settle" do
      expect(result).to be_success
      expect(deletion_request.reload).to be_pending
    end
  end

  context "when a refund that was never sent holds the purge past its limit" do
    let(:deletion_request) do
      create(:organization_deletion_request, organization_id: organization.id, status: :failed, purge_at: 8.days.ago,
        failed_at: 1.hour.ago, last_error:)
    end
    let(:last_error) { {"reason" => "refund_pending"} }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, organization:, customer:, payment_status: :succeeded) }

    before do
      create(:payment, organization:, customer:, payable: invoice, payable_payment_status: :succeeded)
      create(:credit_note, organization:, customer:, invoice:, refund_status: :pending, refund_amount_cents: 120)
    end

    it "waives the refund, so the purge goes through" do
      expect(result).to be_success
      expect(deletion_request.reload).to have_attributes(status: "pending", refund_hold_waived_at: Time.current)

      OrganizationDeletionRequests::PurgeService.call!(deletion_request:)

      expect(deletion_request.reload).to be_purged
    end

    context "when a payment also holds the purge past its limit" do
      before do
        deletion_request.update!(purge_at: 31.days.ago)
        create(:payment, organization:, payable_payment_status: :processing)
      end

      it "refuses the retry and waives nothing" do
        expect(result.error.messages).to eq(status: ["deletion_request_on_hold"])
        expect(deletion_request.reload).to have_attributes(status: "failed", refund_hold_waived_at: nil)
      end
    end

    context "when the request failed for another reason" do
      let(:last_error) { {"reason" => "invoice_generating"} }

      it "waives nothing, so the request fails on the refund and tells CS" do
        expect(result).to be_success
        expect(deletion_request.reload.refund_hold_waived_at).to be_nil

        OrganizationDeletionRequests::PurgeService.call(deletion_request:)

        expect(deletion_request.reload).to be_failed
        expect(deletion_request.last_error).to eq("reason" => "refund_pending")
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
