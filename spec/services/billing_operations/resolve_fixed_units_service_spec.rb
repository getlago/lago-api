# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ResolveFixedUnitsService do
  subject(:result) { described_class.call(contract_rate_card:, obligation:) }

  let(:units_change) do
    create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
      reason: "contract_units_change", billing_at: change_time, target_cycle_started_at: cycle.started_at,
      units: changed_units)
  end
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 3, 1, 5)) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:proration) { true }
  let(:rate_card) { create(:rate_card, organization:, product:, proration:) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 8,
      effective_date: Date.new(2026, 3, 1), billing_anchor_date: Date.new(2026, 3, 1))
  end
  let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 3, 1, 5)) }
  let(:schedule) { Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule }
  let(:full_obligation) { schedule.obligation_at(Time.utc(2026, 3, 1, 5)) }
  let(:cycle) { full_obligation.cycle }
  let(:obligation) { full_obligation }
  let(:inputs) { result.inputs.values.sole }
  let(:change_time) { Time.utc(2026, 3, 15, 16, 30) }
  let(:changed_units) { 5 }

  before do
    rate
    units_change
  end

  context "with a metered card" do
    let(:product) { create(:product, organization:) }
    let(:proration) { false }

    it "leaves quantities to the usage calculation" do
      expect(result.inputs).to eq({})
    end
  end

  it "uses elapsed seconds across a daylight-saving transition" do
    # March has 743 hours in New York. The change comes after 347.5 hours, with 395.5 remaining.
    expect(inputs.fetch(:units)).to be_within(1e-25).of((8 * 347.5.to_d + 5 * 395.5.to_d) / 743)
    expect(inputs).not_to have_key(:proration_ratio) # Keep the schedule's coverage ratio.
    expect(inputs.fetch(:units_intervals).map(&:units)).to eq([8, 5])
  end

  context "when arrears coverage ends during a day" do
    let(:obligation) do
      full_obligation.with(segments: [full_obligation.segments.sole.with(ended_at: Time.utc(2026, 3, 20, 16))])
    end

    it "keeps the calendar proration of the coverage after a seat change" do
      segment = obligation.segments.sole
      expect(obligation.pricing_inputs_for(segment).merge(inputs).fetch(:proration_ratio)).to eq(20.fdiv(31))
    end
  end

  context "when the change is at the next period boundary" do
    let(:change_time) { Time.utc(2026, 4, 1, 4) }

    it "excludes it from the current period" do
      expect(inputs.fetch(:units)).to eq(8)
      expect(inputs.fetch(:units_intervals).size).to eq(1)
    end
  end

  context "when proration is off" do
    let(:proration) { false }

    it "bills 5 units when the seat count drops from 8 to 5" do
      expect(inputs.fetch(:units)).to eq(5)
    end
  end

  context "when the card is paid in advance" do
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, proration: true) }

    it "uses cycle-start units for renewal rather than a later decrease" do
      expect(inputs.fetch(:units)).to eq(8)
    end
  end
end
