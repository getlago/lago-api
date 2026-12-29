# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ReplanUnitsChangesService do
  subject(:result) { described_class.call(changes: [change], schedule:, timestamp:) }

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
  let(:billing_scope) { :cycle }
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, units: 8,
      effective_date: cycle_start.to_date, billing_anchor_date: cycle_start.to_date)
  end
  let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: cycle_start) }
  let(:second_rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: boundary) }
  let(:override) { create(:rate_override, organization:, rate_properties: {"amount" => "17"}) }
  let(:replacements) { card.billing_operations.where(action_type: "reconcile_advance_coverage", reason: :contract_termination) }
  let(:schedule) { Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule }
  let(:change) do
    create(:billing_operation, organization:, customer:, contract_rate_card: card,
      action_type: "reconcile_advance_coverage", units: 10, billing_at: change_at, target_cycle_started_at: cycle_start)
  end

  before do
    renewal = create(:billing_operation, organization:, customer:, contract_rate_card: card,
      action_type: "renew_fixed_advance", billing_at: cycle_start, target_cycle_started_at: cycle_start)
    renewal.segments.create!(organization:, position: 0, rate_card_rate: rate,
      started_at: cycle_start, ended_at: timestamp, units: 8, proration_ratio: 1)
    change.segments.create!(organization:, position: 0, rate_card_rate: rate,
      started_at: change_at, ended_at: boundary, units: 10, prepaid_units: 8, proration_ratio: 1)
    if billing_scope == :cycle
      change.segments.create!(organization:, position: 1, rate_card_rate: second_rate, rate_override: override,
        started_at: boundary, ended_at: cycle_end, units: 10, prepaid_units: 8, proration_ratio: 1)
    end
    contract.update!(status: :terminated, terminated_at: timestamp)
  end

  it "keeps the original rows and replaces only the part before termination" do
    original = change.segments.map(&:attributes)

    expect(result).to be_success
    expect(change.reload).to have_attributes(cancelled_at: timestamp, cancellation_reason: "contract_termination")
    expect(change.segments.map(&:attributes)).to eq(original)
    expect(card.units_changes).to eq([change])

    replacement = replacements.sole
    expect(replacement).to have_attributes(billing_at: change_at, target_cycle_started_at: cycle_start,
      coverage_started_at: change_at, coverage_ended_at: timestamp, units: 10)
    expect(replacement.segments.pluck(:started_at, :ended_at, :units, :prepaid_units)).to eq([
      [change_at, boundary, 10, 8], [boundary, timestamp, 10, 8]
    ])
    expect(replacement.segments.last.rate_override).to eq(override)
  end

  it "does not replace a stale copy of an already cancelled change" do
    stale = card.units_changes.find(change.id)
    result.raise_if_error!
    described_class.call!(changes: [stale], schedule:, timestamp:)

    expect(replacements.count).to eq(1)
  end

  context "when a later catalog edit adds a price boundary" do
    before { create(:rate_card_rate, organization:, rate_card:, effective_from: boundary + 1.day) }

    it "keeps the original rate references without introducing a third price" do
      result.raise_if_error!

      expect(replacements.sole.segments.pluck(:rate_card_rate_id, :rate_override_id)).to eq([
        [rate.id, nil], [second_rate.id, override.id]
      ])
    end
  end

  context "when a saved segment has more prepaid units than the remaining coverage" do
    before { change.segments.last.update!(prepaid_units: 9) }

    it "does not charge again for units recorded as prepaid" do
      result.raise_if_error!

      expect(replacements.sole.segments.pluck(:units, :prepaid_units)).to eq([[10, 8], [10, 9]])
    end
  end

  context "when the saved quantities differ across price boundaries" do
    before { change.segments.last.update!(units: 9) }

    it "retains the requested quantity for each segment" do
      result.raise_if_error!

      expect(replacements.sole.segments.pluck(:units)).to eq([10, 9])
    end
  end

  context "when segment billing has a new price boundary inside the original window" do
    let(:billing_scope) { :segment }
    let(:timestamp) { boundary - 1.day }

    before { create(:rate_card_rate, organization:, rate_card:, effective_from: change_at + 1.day) }

    it "keeps the original rate up to the contract end" do
      result.raise_if_error!

      expect(replacements.sole.segments.sole).to have_attributes(started_at: change_at, ended_at: timestamp, rate_card_rate: rate)
    end
  end

  context "when the last saved quantity is missing" do
    before { change.segments.last.update!(units: nil) }

    it "leaves the original change pending" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(operation: ["missing_saved_units"])
      expect(change.reload.cancelled_at).to be_nil
      expect(replacements).to be_empty
    end
  end

  context "when the change starts at the exclusive contract end" do
    let(:timestamp) { change_at }

    it "cancels the change" do
      expect(result).to be_success
      expect(change.reload).to have_attributes(cancelled_at: timestamp, cancellation_reason: "contract_termination")
      expect(replacements).to be_empty
    end
  end

  context "without a schedule" do
    let(:schedule) { nil }

    it "cancels the change" do
      expect(result).to be_success
      expect(change.reload).to have_attributes(cancelled_at: timestamp, cancellation_reason: "contract_termination")
      expect(replacements).to be_empty
    end
  end
end
