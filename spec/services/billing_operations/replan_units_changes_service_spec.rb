# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ReplanUnitsChangesService do
  subject(:result) { described_class.call(contract_rate_card: card, cycle_starts: [cycle_start], schedule:, timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:cycle_start) { Time.utc(2026, 1, 1) }
  let(:cycle_end) { Time.utc(2026, 2, 1) }
  let(:boundary) { Time.utc(2026, 1, 20) }
  let(:timestamp) { Time.utc(2026, 1, 25) }
  let(:change_at) { Time.utc(2026, 1, 15) }
  let(:contract) { create(:contract, organization:, customer:, started_at: cycle_start) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:rate_card) { create(:rate_card, :advance, organization:, product:, proration: true) }
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 8,
      effective_date: cycle_start.to_date, billing_anchor_date: cycle_start.to_date)
  end
  let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: cycle_start) }
  let(:second_rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: boundary) }
  let(:schedule) { Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule }
  let(:cycle) { cycle_start }
  let(:change) do
    create(:billing_operation, organization:, customer:, contract_rate_card: card,
      action_type: "reconcile_advance_coverage", units: 10, billing_at: change_at, target_cycle_started_at: cycle)
  end

  before do
    renewal = create(:billing_operation, organization:, customer:, contract_rate_card: card,
      action_type: "renew_fixed_advance", billing_at: cycle_start, target_cycle_started_at: cycle_start)
    renewal.segments.create!(organization:, position: 0, rate_card_rate: rate,
      started_at: cycle_start, ended_at: timestamp, units: 8, proration_ratio: 1)
    change.segments.create!(organization:, position: 0, rate_card_rate: rate,
      started_at: change_at, ended_at: boundary, units: 10, prepaid_units: 8, proration_ratio: 1)
    change.segments.create!(organization:, position: 1, rate_card_rate: second_rate,
      started_at: boundary, ended_at: cycle_end, units: 10, prepaid_units: 8, proration_ratio: 1)
    contract.update!(status: :terminated, terminated_at: timestamp)
  end

  it "trims the last segment and keeps the requested and prepaid quantities" do
    expect(result).to be_success
    expect(change.reload.coverage_ended_at).to eq(timestamp)
    expect(change.segments.pluck(:started_at, :ended_at, :units, :prepaid_units)).to eq([
      [change_at, boundary, 10, 8], [boundary, timestamp, 10, 8]
    ])
  end

  context "when the change starts after replacement coverage ends" do
    let(:timestamp) { change_at - 1.day }

    it "cancels the change" do
      expect(result).to be_success
      expect(change.reload).to have_attributes(cancelled_at: timestamp, cancellation_reason: "contract_termination")
    end
  end

  context "without a schedule" do
    let(:schedule) { nil }

    it "cancels the change" do
      expect(result).to be_success
      expect(change.reload).to have_attributes(cancelled_at: timestamp, cancellation_reason: "contract_termination")
    end
  end

  context "with a change in another cycle" do
    let(:cycle) { cycle_start - 1.month }

    it "preserves both saved segments" do
      expect(result).to be_success
      expect(change.reload.cancelled_at).to be_nil
      expect(change.segments.pluck(:ended_at)).to eq([boundary, cycle_end])
    end
  end
end
