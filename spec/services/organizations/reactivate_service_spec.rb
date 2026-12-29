# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::ReactivateService do
  subject(:result) { described_class.call(organization:, actor:, note:) }

  let(:organization) do
    create(:organization, :self_serve, :deactivated, deactivation_reason: "other", deactivation_note: "Chargebacks",
      deactivated_by_user: create(:user))
  end
  let(:actor) { create(:user) }
  let(:note) { "Customer paid the overdue invoice" }

  include_context "with self-serve enabled"

  before { allow(ApiKeys::CacheService).to receive(:expire_all_cache) }

  it "opens the organization again, clears the deactivation and its API key cache" do
    expect(result).to be_success
    expect(organization.reload).to have_attributes(
      activation_status: "active", deactivation_reason: nil, deactivation_note: nil, deactivated_at: nil,
      deactivated_by_user_id: nil
    )
    expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(organization).once
  end

  it "writes the reactivation to the audit log" do
    expect { result }.to change(CsAdminAuditLog, :count).by(1)

    expect(result.audit_log).to have_attributes(
      action: "org_reactivated", organization:, actor_user: actor, feature_type: "organization",
      feature_key: "other", before_value: false, after_value: true,
      reason: "Reactivated: Customer paid the overdue invoice"
    )
  end

  it "tells the CS Slack channel" do
    expect { result }.to have_enqueued_job_after_commit(Admin::SlackNotificationJob)
    expect(Admin::SlackNotificationJob).to have_been_enqueued.with(result.audit_log.id)
  end

  it "saves the pause of its billing and settles it in a job" do
    deactivated_at = organization.reload.deactivated_at

    travel_to(2.days.from_now) do
      expect { result }.to have_enqueued_job_after_commit(Organizations::ResumeBillingJob)
      expect(organization.billing_pauses.sole).to have_attributes(
        started_at: deactivated_at, ended_at: Time.current, settled_at: nil
      )
    end
    expect(Organizations::ResumeBillingJob).to have_been_enqueued.with(organization.billing_pauses.sole)
    expect(organization.billing_paused?).to be(false)
    expect(organization.billing_on_hold?).to be(true)
  end

  context "without a note" do
    let(:note) { " " }

    it "refuses" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(note: ["value_is_mandatory"])
      expect(organization.reload.activation_status).to eq("deactivated")
      expect(CsAdminAuditLog.count).to eq(0)
    end
  end

  context "with a note that is too long" do
    let(:note) { "a" * (Organization::DEACTIVATION_NOTE_MAX_LENGTH + 1) }

    it "refuses" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(note: ["value_is_too_long"])
      expect(organization.reload.activation_status).to eq("deactivated")
    end
  end

  context "with an organization deactivated while it waited for a payment method" do
    let(:organization) { create(:organization, :self_serve, activation_status: "pending_payment_method") }

    before do
      Organizations::DeactivateService.call!(organization:, actor:, reason: "customer_request")
    end

    it "opens it as active" do
      expect(result).to be_success
      expect(organization.reload.activation_status).to eq("active")
    end
  end

  context "with a sandbox locked with its production" do
    let(:organization) { create(:organization, :self_serve, :with_sandbox) }

    before { Organizations::DeactivateService.call!(organization:, actor:, reason: "compliance") }

    it "unlocks the sandbox and clears its API key cache" do
      sandbox = organization.sandbox_organization
      expect(sandbox.sandbox_locked?).to be(true)

      expect(result).to be_success
      expect(sandbox.reload.sandbox_locked?).to be(false)
      production_pause = organization.billing_pauses.sole
      expect(sandbox.billing_pauses.sole).to have_attributes(
        started_at: production_pause.started_at, ended_at: production_pause.ended_at, settled_at: nil
      )
      expect(Organizations::ResumeBillingJob).to have_been_enqueued.with(production_pause)
      expect(Organizations::ResumeBillingJob).to have_been_enqueued.with(sandbox.billing_pauses.sole)
      expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(sandbox).twice
      expect(CsAdminAuditLog.newest_first.first).to have_attributes(action: "org_reactivated", feature_key: "compliance")
    end
  end

  context "with a reason that leaves the sandbox open" do
    let(:organization) { create(:organization, :self_serve, :with_sandbox) }

    before { Organizations::DeactivateService.call!(organization:, actor:, reason: "payment_overdue") }

    it "does not clear the sandbox's API key cache" do
      expect(result).to be_success
      expect(ApiKeys::CacheService).not_to have_received(:expire_all_cache).with(organization.sandbox_organization)
      expect(organization.sandbox_organization.billing_pauses).to be_empty
    end
  end

  context "when self-serve is off" do
    let(:self_serve_env) { {"LAGO_SELF_SERVE_ENABLED" => "false"} }

    it "refuses" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("self_serve_disabled")
      expect(organization.reload.activation_status).to eq("deactivated")
    end
  end

  context "when the audit log cannot be written" do
    before { allow(actor).to receive(:email).and_return(nil) }

    it "stores nothing" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(organization.reload.activation_status).to eq("deactivated")
      expect(ApiKeys::CacheService).not_to have_received(:expire_all_cache)
    end
  end

  context "with an active organization" do
    let(:organization) { create(:organization) }

    it "refuses" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("organization_not_deactivated")
      expect(CsAdminAuditLog.count).to eq(0)
    end

    it "sends nothing to Slack" do
      expect { result }.not_to have_enqueued_job(Admin::SlackNotificationJob)
    end
  end

  context "without an organization" do
    let(:organization) { nil }

    it "fails with not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
