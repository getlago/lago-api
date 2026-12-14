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

    it "raises once the retries are spent" do
      job = described_class.new(organization)
      job.exception_executions = {[BaseService::FailedResult, LagoHttpClient::HttpError].to_s => 14}

      expect { job.perform_now }.to raise_error(BaseService::ValidationFailure)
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
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [organization] }
  end
end
