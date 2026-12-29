# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::BuildReconciliationObligationService do
  subject(:result) { described_class.call(schedule:, target_cycle_started_at:) }

  let(:target_cycle_started_at) { Time.utc(2026, 11, 1) }
  let(:boundary) { Time.utc(2026, 11, 15) }
  let(:cycle_ended_at) { Time.utc(2026, 12, 1) }
  let(:cycle) do
    Billing::Cycle.new(index: 0, started_at: target_cycle_started_at, ended_at: cycle_ended_at, phase: Billing::Phase.default, calendar: nil)
  end
  let(:terms) { Billing::Terms.new(timing: :advance, prorated: true, billing_scope: :segment) }
  let(:first_segment) do
    Billing::Segments::Slice.new(started_at: target_cycle_started_at, ended_at: boundary, rate: instance_double(RateCardRate))
  end
  let(:second_segment) do
    Billing::Segments::Slice.new(started_at: boundary, ended_at: cycle_ended_at, rate: instance_double(RateCardRate))
  end
  let(:first_obligation) do
    Billing::Obligation.new(cycle:, segments: [first_segment].freeze, billing_at: target_cycle_started_at, terms:)
  end
  let(:second_obligation) do
    first_obligation.with(segments: [second_segment].freeze, billing_at: boundary)
  end
  let(:obligations) { [first_obligation, second_obligation].freeze }
  let(:schedule) { instance_double(Billing::RateCards::Schedule) }

  before do
    allow(schedule).to receive(:obligations_for_cycle).with(target_cycle_started_at).and_return(obligations)
  end

  it "returns the entire cycle with the first obligation's metadata and the original segments in schedule order" do
    expect(result).to be_success
    expect(result.obligation).to eq(first_obligation.with(segments: [first_segment, second_segment]))
    expect(result.obligation.segments).to match([equal(first_segment), equal(second_segment)])
    expect(first_obligation.segments).to eq([first_segment])
    expect(second_obligation.segments).to eq([second_segment])
  end

  # The target cycle saved on a renewal is a UTC instant of the card's calendar.
  context "with a card schedule after the customer timezone changed" do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo") }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 11, 1)) }
    let(:rate_card) { create(:rate_card, organization:, product: create(:product, :fixed, organization:), billing_timing: "advance") }
    let(:card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "UTC",
        effective_date: Date.new(2026, 11, 1), billing_anchor_date: Date.new(2026, 11, 1))
    end
    # Built in the outer before, so the rate is created here.
    let(:schedule) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 11, 1),
        billing_interval_count: 1, billing_interval_unit: "month")
      Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule
    end

    # The outer stub stands in for a schedule; this one reads the real card calendar.
    before { allow(schedule).to receive(:obligations_for_cycle).and_call_original }

    it "finds the saved UTC target cycle on the card's calendar" do
      expect(result.obligation.cycle).to have_attributes(started_at: target_cycle_started_at, ended_at: cycle_ended_at)
      expect(result.obligation.segments.map { [it.started_at, it.ended_at] }).to eq([[target_cycle_started_at, cycle_ended_at]])
    end

    context "when the target is not a cycle start of the card's calendar" do
      let(:target_cycle_started_at) { Time.utc(2026, 10, 31, 15) } # Nov 1 00:00 in Tokyo

      it "does not substitute a neighbouring cycle" do
        expect(result).to be_success
        expect(result.obligation).to be_nil
      end
    end

    context "when the target is at the end of the contract" do
      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 11, 1), ended_at: cycle_ended_at) }
      let(:target_cycle_started_at) { cycle_ended_at }

      it "succeeds without an obligation" do
        expect(result).to be_success
        expect(result.obligation).to be_nil
      end
    end
  end

  context "when the schedule has no obligations for the target cycle" do
    let(:obligations) { [] }

    it "succeeds without an obligation" do
      expect(result).to be_success
      expect(result.obligation).to be_nil
    end
  end
end
