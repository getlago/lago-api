# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::ReplayDraftUsageJob do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }
  let(:product) { create(:product, organization:, billable_metric:) }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "advance") }
  let(:contract) { create(:contract, organization:, started_at: Time.zone.parse("2026-11-01")) }
  let(:published_at) { Time.zone.parse("2026-11-20 10:00:00") }

  around { |example| travel_to(published_at + 1.minute) { example.run } }

  before do
    create(:contract_rate_card, organization:, contract:, rate_card:)
    # What the replay used to bill: usage priced in advance, received after the start.
    create(:event, organization_id: organization.id, external_subscription_id: contract.external_id,
      code: billable_metric.code, timestamp: Time.zone.parse("2026-11-05 10:00:00"))
    allow(Events::PayInAdvanceService).to receive(:call!)
  end

  it "bills nothing for a job enqueued before the deploy" do
    expect { described_class.perform_now(contract, published_at) }.not_to change(Fee, :count)
    expect(Events::PayInAdvanceService).not_to have_received(:call!)
  end
end
