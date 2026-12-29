# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::ResumeOrganizationsBillingJob do
  let(:billing_pause) { create(:organization_billing_pause) }

  before do
    billing_pause
    create(:organization_billing_pause, :caught_up)
  end

  it "enqueues a job for each pause that is not settled" do
    expect { described_class.perform_now }.to have_enqueued_job(Organizations::ResumeBillingJob).once.with(billing_pause)
  end
end
