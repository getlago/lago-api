# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::Obligation do
  subject(:ratio) { obligation.proration_ratio_for(segment) }

  let(:terms) { Billing::Terms.new(timing: :arrears, prorated:) }
  let(:prorated) { true }
  let(:timezone) { "UTC" }
  let(:anchor_date) { Date.new(2026, 2, 1) }
  let(:interval_unit) { :month }
  let(:calendar) do
    Billing::Calendar.new(
      anchor_date:, interval: Billing::Interval.new(count: 1, unit: interval_unit), timezone:
    )
  end
  let(:cycle_started_at) { Time.utc(2026, 2, 1) }
  let(:cycle_ended_at) { Time.utc(2026, 3, 1) }
  let(:cycle) do
    Billing::Cycle.new(
      index: 0, started_at: cycle_started_at, ended_at: cycle_ended_at,
      phase: Billing::Phase.default, calendar:
    )
  end
  let(:base_rate) { instance_double(RateCardRate, billing_interval_count: 1, billing_interval_unit: "month") }
  let(:started_at) { cycle_started_at }
  let(:ended_at) { cycle_ended_at }
  let(:segment) { Billing::Segments::Slice.new(started_at:, ended_at:, rate: base_rate) }
  let(:obligation) { described_class.new(cycle:, segments: [segment], billing_at: cycle_ended_at, terms:) }

  describe "#adjustment_proration_ratio_for" do
    let(:started_at) { Time.utc(2026, 2, 15, 12) }

    it "uses the exact time left in the calendar interval" do
      expect(obligation.adjustment_proration_ratio_for(segment)).to eq(Rational(27, 56).to_d(30)) # 13.5 of 28 days.
    end

    context "without proration" do
      let(:prorated) { false }

      it "prices the full quantity" do
        expect(obligation.adjustment_proration_ratio_for(segment)).to eq(1)
      end
    end
  end

  describe "coverage bounds" do
    let(:started_at) { cycle_started_at + 1.day }
    let(:ended_at) { cycle_ended_at - 2.days }
    let(:last_segment) { segment.with(started_at: ended_at, ended_at: cycle_ended_at - 1.day) }
    let(:obligation) { super().with(segments: [segment, last_segment]) }

    it "uses the first and last priced segments rather than the cycle bounds" do
      expect(obligation.coverage_started_at).to eq(started_at)
      expect(obligation.coverage_ended_at).to eq(cycle_ended_at - 1.day)
    end

    it "keeps the cycle's duration independent of its priced coverage" do
      expect(obligation.cycle_duration_in_days).to eq(28)
    end
  end

  describe "#segment_at" do
    let(:started_at) { cycle_started_at + 1.day }
    let(:ended_at) { Time.utc(2026, 2, 15) }
    let(:last_started_at) { ended_at }
    let(:last_segment) { segment.with(started_at: last_started_at, ended_at: cycle_ended_at - 1.day) }
    let(:obligation) { super().with(segments: [segment, last_segment].freeze) }

    it "selects the priced segment covering each queried instant, including the opening bound" do
      expect(obligation.segment_at(ended_at)).to be(last_segment)
      expect(obligation.segment_at(ended_at - Rational(1, 1_000_000))).to be(segment)
      expect(obligation.segment_at(started_at)).to be(segment)
    end

    it "returns nothing outside priced coverage, including at the final end" do
      expect(obligation.segment_at(started_at - 1.second)).to be_nil
      expect(obligation.segment_at(last_segment.ended_at)).to be_nil
      expect(obligation.segment_at(last_segment.ended_at + 1.second)).to be_nil
    end

    context "with a gap between priced segments" do
      let(:last_started_at) { ended_at + 1.day }

      it "returns nothing in the gap rather than falling back to an older segment" do
        expect(obligation.segment_at(ended_at + 1.hour)).to be_nil
      end
    end

    context "without segments" do
      let(:obligation) { super().with(segments: []) }

      it "returns nothing" do
        expect(obligation.segment_at(started_at)).to be_nil
      end
    end
  end

  describe "#starts_on_or_after?" do
    let(:started_at) { cycle_started_at + 1.day }

    it "compares the first priced segment's start, inclusively" do
      expect(obligation.starts_on_or_after?(cycle_started_at)).to be(true)
      expect(obligation.starts_on_or_after?(started_at)).to be(true)
      expect(obligation.starts_on_or_after?(started_at + 1.second)).to be(false)
    end
  end

  describe "#operation_billing_at" do
    let(:termination_at) { Time.utc(2026, 3, 5) }
    let(:terminated_obligation) { obligation.with(termination_billing_at: termination_at) }

    it "keeps the natural date for an initial selection or an already reached date" do
      expect(terminated_obligation.operation_billing_at).to eq(cycle_ended_at)
      expect(terminated_obligation.operation_billing_at(after: cycle_ended_at)).to eq(cycle_ended_at)
      expect(terminated_obligation.operation_billing_at(after: termination_at)).to eq(cycle_ended_at)
    end

    it "uses the termination date for a continuation without changing the obligation" do
      expect(terminated_obligation.operation_billing_at(after: cycle_started_at)).to eq(termination_at)
      expect(terminated_obligation.billing_at).to eq(cycle_ended_at)
      expect(terminated_obligation.cycle).to be(cycle)
      expect(terminated_obligation.segments).to eq([segment])
      expect(terminated_obligation.terms).to be(terms)
    end

    it "supports the original constructor and keeps natural dates without termination metadata" do
      expect(obligation.termination_billing_at).to be_nil
      expect(obligation.operation_billing_at(after: cycle_started_at)).to eq(cycle_ended_at)
    end
  end

  describe "#proration_ratio_for" do
    it "gives a full calendar cycle a ratio of one" do
      expect(ratio).to eq(1.0)
    end

    context "with a partial segment" do
      let(:started_at) { Time.utc(2026, 2, 10) }

      it "measures 19 of February's 28 days" do
        expect(ratio).to eq(19.fdiv(28))
      end
    end

    context "with a partial first cycle" do
      let(:cycle_started_at) { Time.utc(2026, 2, 10) }

      it "keeps the full calendar month as the denominator" do
        expect(ratio).to eq(19.fdiv(28))
      end
    end

    context "with cuts on both sides" do
      let(:started_at) { Time.utc(2026, 2, 8) }
      let(:ended_at) { Time.utc(2026, 2, 22) }

      it "measures 14 of February's 28 days" do
        expect(ratio).to eq(14.fdiv(28))
      end
    end

    context "with midday cuts" do
      let(:started_at) { Time.utc(2026, 2, 8, 12) }
      let(:ended_at) { Time.utc(2026, 2, 22, 12) }

      it "assigns days by local midnights" do
        expect(ratio).to eq(14.fdiv(28))
      end
    end

    context "with no local midnight in the segment" do
      let(:started_at) { Time.utc(2026, 2, 8, 8) }
      let(:ended_at) { Time.utc(2026, 2, 8, 12) }

      it "gives the segment a zero ratio" do
        expect(ratio).to eq(0.0)
      end
    end

    context "with a termination clamp" do
      let(:cycle_ended_at) { Time.utc(2026, 2, 16) }

      it "measures the 15 covered days against the full month" do
        expect(ratio).to eq(15.fdiv(28))
      end
    end

    context "when proration is disabled" do
      let(:prorated) { false }
      let(:started_at) { Time.utc(2026, 2, 10) }
      let(:cycle_ended_at) { Time.utc(2026, 2, 16) }

      it "gives partial coverage a ratio of one" do
        expect(ratio).to eq(1.0)
      end
    end

    context "with a monthly cycle and a weekly base rate" do
      let(:anchor_date) { Date.new(2026, 1, 1) }
      let(:cycle_started_at) { Time.utc(2026, 1, 1) }
      let(:cycle_ended_at) { Time.utc(2026, 2, 1) }
      let(:started_at) { Time.utc(2026, 1, 15) }
      let(:base_rate) { instance_double(RateCardRate, billing_interval_count: 1, billing_interval_unit: "week") }

      it "uses 31 cycle days rather than the base rate's cadence" do
        expect(ratio).to eq(17.fdiv(31))
      end
    end

    context "with a weekly cycle and a monthly base rate" do
      let(:interval_unit) { :week }
      let(:cycle_ended_at) { Time.utc(2026, 2, 8) }
      let(:started_at) { Time.utc(2026, 2, 3) }

      it "uses seven cycle days rather than the base rate's cadence" do
        expect(ratio).to eq(5.fdiv(7))
      end
    end

    context "with a daylight saving transition" do
      let(:timezone) { "America/New_York" }
      let(:zone) { Time.find_zone!(timezone) }
      let(:anchor_date) { Date.new(2026, 3, 1) }
      let(:cycle_started_at) { zone.local(2026, 3, 1) }
      let(:cycle_ended_at) { zone.local(2026, 4, 1) }
      let(:started_at) { zone.local(2026, 3, 8) }
      let(:ended_at) { zone.local(2026, 3, 10) }

      it "measures two local days of the 31-day March cycle" do
        expect(ratio).to eq(2.fdiv(31))
      end
    end
  end
end
