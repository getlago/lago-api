# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::ResumeBillingJob do
  let(:billing_pause) { create(:organization_billing_pause) }

  it "settles the pause" do
    described_class.perform_now(billing_pause)
    expect(billing_pause.reload.settled_at).to be_present
  end

  context "when a customer's billing lock is held" do
    before do
      allow(Organizations::ResumeBillingService).to receive(:call!)
        .and_raise(BaseService::LockAcquisitionFailure.new(nil, code: "lock_acquisition_failed", error_message: "Failed to acquire lock"))
    end

    it "retries the job" do
      expect { described_class.perform_now(billing_pause) }.to have_enqueued_job(described_class)
    end
  end
end
