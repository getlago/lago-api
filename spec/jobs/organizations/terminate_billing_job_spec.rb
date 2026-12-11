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

    it "raises, so the job is kept for a retry" do
      expect { described_class.perform_now(organization) }.to raise_error(BaseService::ValidationFailure)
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
