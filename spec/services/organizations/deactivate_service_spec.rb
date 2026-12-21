# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::DeactivateService do
  subject(:result) { described_class.call(organization:, actor:, reason:, note:) }

  let(:organization) { create(:organization, :self_serve) }
  let(:actor) { create(:user) }
  let(:reason) { "payment_overdue" }
  let(:note) { nil }

  include_context "with self-serve enabled"

  before { allow(ApiKeys::CacheService).to receive(:expire_all_cache) }

  it "stores who deactivated the organization, when and why, and clears its API key cache" do
    freeze_time do
      expect(result).to be_success
      expect(result.organization).to eq(organization)
      expect(organization.reload).to have_attributes(
        activation_status: "deactivated", deactivation_reason: "payment_overdue", deactivation_note: nil,
        deactivated_at: Time.current, deactivated_by_user: actor
      )
    end
    expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(organization).once
  end

  it "writes the deactivation to the audit log" do
    expect { result }.to change(CsAdminAuditLog, :count).by(1)

    expect(result.audit_log).to have_attributes(
      action: "org_deactivated", organization:, actor_user: actor, actor_email: actor.email,
      feature_type: "organization", feature_key: "payment_overdue", before_value: true, after_value: false,
      reason: "Deactivated (payment overdue)"
    )
  end

  it "tells the CS Slack channel" do
    expect { result }.to have_enqueued_job_after_commit(Admin::SlackNotificationJob)
    expect(Admin::SlackNotificationJob).to have_been_enqueued.with(result.audit_log.id)
  end

  it "records the change in the audit trail", versioning: true do
    expect { result }.to change { organization.versions.count }.by(1)
  end

  context "with the fraud reason" do
    let(:organization) { create(:organization, :self_serve, :with_sandbox) }
    let(:reason) { "fraud" }

    it "locks the sandbox too and clears its API key cache" do
      sandbox = organization.sandbox_organization

      expect(result).to be_success
      expect(organization.reload.deactivated_for_fraud?).to be(true)
      expect(sandbox.reload.activation_status).to eq("active")
      expect(sandbox.sandbox_locked?).to be(true)
      expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(sandbox).once
      expect(CsAdminAuditLog.sole).to have_attributes(action: "org_deactivated", feature_key: "fraud")
    end
  end

  context "with a reason that leaves the sandbox open" do
    let(:organization) { create(:organization, :self_serve, :with_sandbox) }

    it "does not clear the sandbox's API key cache" do
      expect(result).to be_success
      expect(ApiKeys::CacheService).not_to have_received(:expire_all_cache).with(organization.sandbox_organization)
    end
  end

  context "with the other reason and no note" do
    let(:reason) { "other" }
    let(:note) { "   " }

    it "refuses and stores nothing" do
      expect { result }.not_to change(CsAdminAuditLog, :count)

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(note: ["value_is_mandatory"])
      expect(organization.reload.activation_status).to eq("active")
    end
  end

  context "with the other reason and a note" do
    let(:reason) { "other" }
    let(:note) { "  Duplicate account of a closed customer " }

    it "stores the note and puts it in the audit log" do
      expect(result).to be_success
      expect(organization.reload.deactivation_note).to eq("Duplicate account of a closed customer")
      expect(result.audit_log.reason).to eq("Deactivated (other): Duplicate account of a closed customer")
    end
  end

  context "with a note that is too long" do
    let(:note) { "a" * (Organization::DEACTIVATION_NOTE_MAX_LENGTH + 1) }

    it "refuses" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(note: ["value_is_too_long"])
    end
  end

  context "with an unknown reason" do
    let(:reason) { "bored" }

    it "refuses" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(reason: ["value_is_invalid"])
    end
  end

  context "with a sales-led organization" do
    let(:organization) { create(:organization) }

    it "deactivates it" do
      expect(result).to be_success
      expect(organization.reload.activation_status).to eq("deactivated")
    end
  end

  context "with an organization waiting for a payment method" do
    let(:organization) { create(:organization, :self_serve, activation_status: "pending_payment_method") }

    it "deactivates it and keeps the earlier status in the audit log" do
      expect(result).to be_success
      expect(organization.reload.activation_status).to eq("deactivated")
      expect(result.audit_log).to have_attributes(
        before_value: false, reason: "Deactivated (payment overdue), was waiting for a payment method"
      )
    end
  end

  context "when self-serve is off" do
    let(:self_serve_env) { {"LAGO_SELF_SERVE_ENABLED" => "false"} }

    it "refuses, since every organization would still read active" do
      expect { result }.not_to change(CsAdminAuditLog, :count)

      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("self_serve_disabled")
      expect(organization.reload.activation_status).to eq("active")
    end
  end

  context "with an organization that no longer passes its other validations" do
    before { organization.update_column(:invoice_footer, "a" * 601) } # rubocop:disable Rails/SkipsModelValidations

    it "deactivates it all the same" do
      expect(result).to be_success
      expect(organization.reload.activation_status).to eq("deactivated")
    end
  end

  context "with a sandbox" do
    let(:organization) { create(:organization, :sandbox, production_organization: create(:organization)) }

    it "refuses" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("sandbox_cannot_be_deactivated")
      expect(CsAdminAuditLog.count).to eq(0)
    end
  end

  context "with an organization already deactivated" do
    let(:organization) { create(:organization, :deactivated) }
    let(:reason) { "fraud" }

    it "does not tell the CS Slack channel" do
      expect { result }.not_to have_enqueued_job(Admin::SlackNotificationJob)
    end

    it "refuses and keeps the first reason" do
      expect(result).to be_failure
      expect(result.error.code).to eq("organization_already_deactivated")
      expect(organization.reload.deactivation_reason).to eq("payment_overdue")
      expect(ApiKeys::CacheService).not_to have_received(:expire_all_cache)
    end
  end

  context "with a stale copy of an organization deactivated meanwhile" do
    subject(:result) { described_class.call(organization: stale, actor:, reason:, note:) }

    let(:stale) { Organization.find(organization.id) }

    before do
      stale
      organization.update!(activation_status: "deactivated", deactivation_reason: "fraud", deactivated_at: Time.current)
    end

    it "reads it again under the lock and refuses" do
      expect(result).to be_failure
      expect(result.error.code).to eq("organization_already_deactivated")
    end
  end

  context "when the audit log cannot be written" do
    before { allow(actor).to receive(:email).and_return(nil) }

    it "stores nothing" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(organization.reload.activation_status).to eq("active")
      expect(ApiKeys::CacheService).not_to have_received(:expire_all_cache)
    end
  end

  context "without an organization" do
    let(:organization) { nil }

    it "fails with not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
