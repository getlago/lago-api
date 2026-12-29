# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::ResumeBillingJob do
  let(:billing_pause) { create(:organization_billing_pause) }

  it "settles the pause" do
    described_class.perform_now(billing_pause)
    expect(billing_pause.reload.caught_up_at).to be_present
  end
end
