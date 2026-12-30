# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::TerminateBillingJob do
  let(:organization) { create(:organization) }
  let(:subscription) { create(:subscription, :pending, organization:) }

  before { subscription }

  it "terminates the organization's billing" do
    described_class.perform_now(organization)

    expect(subscription.reload).to be_canceled
  end

  context "when a termination fails" do
    before do
      allow(Subscriptions::TerminateService).to receive(:call)
        .and_return(BaseResult.new.single_validation_failure!(field: :subscription, error_code: "cannot_terminate"))
    end

    it "retries the job later" do
      expect { described_class.perform_now(organization) }.to have_enqueued_job(described_class).with(organization)
    end
  end

  context "when a subscription waits for its taxes" do
    before do
      allow(Subscriptions::TerminateService).to receive(:call)
        .and_return(BaseResult.new.not_allowed_failure!(code: "cannot_terminate_with_pending_taxes"))
    end

    it "retries the job later" do
      expect { described_class.perform_now(organization) }.to have_enqueued_job(described_class).with(organization)
    end
  end

  context "when a provider call fails" do
    before do
      allow(Subscriptions::TerminateService).to receive(:call)
        .and_raise(LagoHttpClient::HttpError.new(500, "error", URI("https://example.com")))
    end

    it "retries the job later" do
      expect { described_class.perform_now(organization) }.to have_enqueued_job(described_class).with(organization)
    end
  end

  context "when the termination keeps failing" do
    before do
      allow(Subscriptions::TerminateService).to receive(:call)
        .and_return(BaseResult.new.single_validation_failure!(field: :subscription, error_code: "cannot_terminate"))
    end

    let(:job) { described_class.new(organization).tap { it.exception_executions = {[StandardError].to_s => 14} } }

    it "raises once the retries are spent" do
      expect { job.perform_now }.to raise_error(BaseService::ValidationFailure)
      expect(OrganizationDeletionRequests::NotifyJob).not_to have_been_enqueued
    end

    context "with a deletion request" do
      let(:deletion_request) { create(:organization_deletion_request, organization_id: organization.id) }

      before { deletion_request }

      it "tells CS with the error class, and raises" do
        expect { job.perform_now }.to raise_error(BaseService::ValidationFailure)
        expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
          .with(deletion_request.id, "termination_failed", organization.id, "BaseService::ValidationFailure")
      end

      context "when the organization is the sandbox" do
        let(:production) { create(:organization) }
        let(:organization) { create(:organization, :sandbox, production_organization: production) }
        let(:deletion_request) { create(:organization_deletion_request, organization_id: production.id) }

        it "tells CS through the request of its production" do
          expect { job.perform_now }.to raise_error(BaseService::ValidationFailure)
          expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
            .with(deletion_request.id, "termination_failed", organization.id, "BaseService::ValidationFailure")
        end
      end
    end
  end

  context "when a customer's billing lock is held" do
    before do
      allow(Organizations::TerminateBillingService).to receive(:call!)
        .and_raise(BaseService::LockAcquisitionFailure.new(nil, code: "lock_acquisition_failed", error_message: "Failed to acquire lock"))
    end

    it "retries the job instead of dying" do
      expect { described_class.perform_now(organization) }.to have_enqueued_job(described_class)
    end

    context "when its retries are spent" do
      let(:deletion_request) { create(:organization_deletion_request, organization_id: organization.id) }
      let(:job) do
        described_class.new(organization).tap do
          it.exception_executions = {[BaseService::LockAcquisitionFailure].to_s => described_class::MAX_LOCK_RETRY_ATTEMPTS - 1}
        end
      end

      before { deletion_request }

      it "tells CS with the error class, and raises" do
        expect { job.perform_now }.to raise_error(BaseService::LockAcquisitionFailure)
        expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
          .with(deletion_request.id, "termination_failed", organization.id, "BaseService::LockAcquisitionFailure")
      end
    end
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [organization] }
  end
end
