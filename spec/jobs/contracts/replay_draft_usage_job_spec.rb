# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::ReplayDraftUsageJob do
  let(:contract) { create(:contract) }

  it "bills nothing for a job enqueued before the deploy" do
    expect { described_class.perform_now(contract, Time.current) }.not_to change(Fee, :count)
  end
end
