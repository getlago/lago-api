# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admin::RequestOrganizationDeletionService do
  subject(:result) { described_class.call(actor:, organization:, organization_name:, reason:) }

  let(:actor) { create(:user, email: "cs@getlago.com", cs_admin: true) }
  let(:organization) { create(:organization, name: "ACME Corp") }
  let(:organization_name) { "ACME Corp" }
  let(:reason) { "The customer asked for the deletion of their data" }

  before { freeze_time }

  it "creates a pending request purged in 90 days and closes the organization" do
    expect(result).to be_success
    expect(result.deletion_request).to have_attributes(
      organization_id: organization.id,
      status: "pending",
      purge_at: 90.days.from_now,
      requested_by_user: actor,
      reason:,
      attempts: 0,
      deleted_counts: {}
    )
    expect(organization.reload.deletion_requested_at).to eq(Time.current)
    expect(organization).to be_pending_deletion
  end

  it "audits the request and notifies Slack once, after commit" do
    expect { result }.to have_enqueued_job_after_commit(Admin::SlackNotificationJob)

    expect(CsAdminAuditLog.pluck(:organization_id, :action, :feature_type, :feature_key, :reason))
      .to eq([[organization.id, "deletion_requested", "organization", result.deletion_request.id, reason]])
  end

  it "terminates the organization's billing after commit" do
    expect { result }.to have_enqueued_job_after_commit(Organizations::TerminateBillingJob).with(organization)
  end

  context "with an API key cached before the request", cache: :memory do
    let(:api_key) { create(:api_key, organization:) }

    before { ApiKeys::CacheService.call(api_key.value, with_cache: true) }

    it "expires it, so REST reads the closed organization" do
      result

      _, cached_organization = ApiKeys::CacheService.call(api_key.value, with_cache: true)
      expect(cached_organization).to be_pending_deletion
    end
  end

  context "with a sandbox" do
    let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }
    let(:sandbox_api_key) { create(:api_key, organization: sandbox) }

    before { sandbox_api_key }

    it "closes the sandbox under the production's request" do
      expect(result).to be_success
      expect(sandbox.reload.deletion_requested_at).to eq(Time.current)
      expect(OrganizationDeletionRequest.pluck(:organization_id)).to eq([organization.id])
    end

    it "audits the request on both organizations, in one batch" do
      expect(result).to be_success

      rows = CsAdminAuditLog.where(action: :deletion_requested).pluck(:organization_id, :batch_id)
      expect(rows.map(&:first)).to match_array([organization.id, sandbox.id])
      expect(rows.map(&:last).uniq.size).to eq(1)
    end

    it "terminates the billing of the production after commit" do
      expect { result }.to have_enqueued_job_after_commit(Organizations::TerminateBillingJob).with(organization)
    end

    it "terminates the billing of the sandbox after commit" do
      expect { result }.to have_enqueued_job_after_commit(Organizations::TerminateBillingJob).with(sandbox)
    end

    it "expires the API key cache of the sandbox", cache: :memory do
      ApiKeys::CacheService.call(sandbox_api_key.value, with_cache: true)
      result

      _, cached_organization = ApiKeys::CacheService.call(sandbox_api_key.value, with_cache: true)
      expect(cached_organization).to be_pending_deletion
    end
  end

  context "without an actor, from the self-hosted rake task" do
    let(:actor) { nil }

    it "creates the same pending request, with no requester" do
      expect(result).to be_success
      expect(result.deletion_request).to have_attributes(
        organization_id: organization.id, status: "pending", purge_at: 90.days.from_now, requested_by_user: nil, reason:
      )
      expect(organization.reload.deletion_requested_at).to eq(Time.current)
    end

    it "terminates the organization's billing after commit" do
      expect { result }.to have_enqueued_job_after_commit(Organizations::TerminateBillingJob).with(organization)
    end

    it "writes no CS admin audit log and notifies no one" do
      expect { result }.not_to have_enqueued_job(Admin::SlackNotificationJob)
      expect(CsAdminAuditLog.count).to eq(0)
    end
  end

  context "when the organization does not exist" do
    let(:organization) { nil }

    it "answers not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("organization_not_found")
    end
  end

  context "when the retyped name does not match" do
    let(:organization_name) { "ACME" }

    it "refuses it and requests nothing" do
      expect(result.error.messages).to eq(organization_name: ["value_does_not_match"])
      expect(OrganizationDeletionRequest.count).to eq(0)
      expect(organization.reload.deletion_requested_at).to be_nil
    end
  end

  context "with a sandbox organization" do
    let(:production) { create(:organization) }
    let(:organization) { create(:organization, :sandbox, production_organization: production, name: "ACME Corp") }

    it "refuses it, as a sandbox is deleted with its production" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("sandbox_managed_by_production")
      expect(OrganizationDeletionRequest.count).to eq(0)
      expect(organization.reload.deletion_requested_at).to be_nil
    end
  end

  context "when a deletion was already requested" do
    before { create(:organization_deletion_request, organization_id: organization.id) }

    it "answers as the uniqueness validation would" do
      expect(result.error.messages).to eq(organization: ["value_already_exist"])
      expect(CsAdminAuditLog.count).to eq(0)
    end

    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job(Organizations::TerminateBillingJob)
    end
  end

  context "with a reason that is too short" do
    let(:reason) { "short" }

    it "refuses it and requests nothing" do
      expect(result.error.messages).to eq(reason: ["value_is_too_short"])
      expect(OrganizationDeletionRequest.count).to eq(0)
      expect(organization.reload.deletion_requested_at).to be_nil
    end
  end
end
