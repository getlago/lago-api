# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingSegments::BuildCycleUsageTrackerService do
  subject(:cycle_usage_tracker) do
    described_class.call!(segments:, obligation:, timestamp:).cycle_usage_tracker
  end

  let(:obligation) { instance_double(Billing::Obligation, coverage_started_at: first.started_at) }
  let(:segments) { [first, second] }
  let(:timestamp) { nil }

  let(:organization) { build(:organization, feature_flags: ["product_catalog"]) }
  let(:metric) { build(:billable_metric, aggregation_type:, recurring:) }
  let(:aggregation_type) { :latest_agg }
  let(:recurring) { false }
  let(:proration) { false }
  let(:rate_card) { build(:rate_card, product: build(:product, billable_metric: metric), billing_timing:, proration:) }
  let(:billing_timing) { :arrears }
  let(:billing_scope) { :cycle }
  let(:card) { build(:contract_rate_card, rate_card:, billing_scope:) }
  let(:first_properties) { {} }
  let(:first) { build(:billing_segment, organization:, contract_rate_card: card, rate_properties: first_properties) }
  let(:second_started_at) { BillingSegment.exclusive_end(first.ended_at) }
  let(:second_properties) { {} }
  let(:second_model) { :volume }
  let(:second) do
    build(:billing_segment, organization:, contract_rate_card: card, started_at: second_started_at,
      ended_at: BillingSegment.inclusive_end(second_started_at + 1.month),
      rate_override: build(:rate_override, rate_model: second_model, rate_properties: second_properties))
  end

  it "aggregates the first segment without pricing it when a later rate closes the run" do
    expect(cycle_usage_tracker).to be_a(Fees::ChargeService::Trackers::CycleClosingUnits)
    expect(cycle_usage_tracker.aggregate_only?(first)).to be(true)
    expect(cycle_usage_tracker.aggregate_only?(second)).to be(false)
  end

  context "with a future closing rate" do
    let(:timestamp) { first.started_at }
    let(:first) { super().tap { it.rate_card_rate.rate_model = :percentage } }
    let(:first_properties) { {"rate" => "10", "per_transaction_min_amount" => "0.0001"} }

    it "keeps closing-value aggregation without suppressing the reached segment's pricing" do
      expect(cycle_usage_tracker).to be_a(Fees::ChargeService::Trackers::CycleClosingUnits)
      expect(cycle_usage_tracker.aggregate_only?(first)).to be(false)
    end
  end

  context "when pricing group keys are reordered" do
    let(:first_properties) { {"pricing_group_keys" => %w[country region]} }
    let(:second_properties) { {"pricing_group_keys" => %w[region country]} }

    it "keeps both segments in the same pricing run" do
      expect(cycle_usage_tracker.aggregate_only?(first)).to be(true)
      expect(cycle_usage_tracker.aggregate_only?(second)).to be(false)
    end
  end

  context "when the pricing group keys change" do
    let(:second_properties) { {"pricing_group_keys" => ["region"]} }

    it "prices each run independently" do
      expect(segments.map { |segment| cycle_usage_tracker.aggregate_only?(segment) }).to eq([false, false])
    end
  end

  context "with a coverage gap" do
    let(:second_started_at) { super() + 1.day }

    it "prices each run independently" do
      expect(segments.map { |segment| cycle_usage_tracker.aggregate_only?(segment) }).to eq([false, false])
    end
  end

  context "when the effective override is Percentage" do
    let(:second_model) { :percentage }

    {
      "fixed_amount" => "0.10",
      "free_units_per_events" => "1",
      "free_units_per_total_aggregation" => "0.20",
      "per_transaction_min_amount" => "0",
      "per_transaction_max_amount" => 0
    }.each do |property, value|
      context "with #{property}" do
        let(:second_properties) { {"rate" => "10", property => value} }

        it "keeps per-segment pricing throughout the run" do
          expect(segments.map { |segment| cycle_usage_tracker.aggregate_only?(segment) }).to eq([false, false])
        end
      end
    end

    context "without event-sensitive options" do
      let(:second_properties) do
        {"rate" => "10", "fixed_amount" => "0.00", "free_units_per_events" => 0, "free_units_per_total_aggregation" => "0E-3"}
      end

      it "prices the run once using the override" do
        expect(cycle_usage_tracker.aggregate_only?(first)).to be(true)
      end
    end

    context "when only earlier compatible segments have been reached" do
      let(:segments) { [first, middle, second] }
      let(:middle) do
        build(:billing_segment, organization:, contract_rate_card: card,
          started_at: BillingSegment.exclusive_end(first.ended_at), ended_at: BillingSegment.inclusive_end(second_started_at))
      end
      let(:second_started_at) { super() + 1.week }
      let(:second_properties) { {"rate" => "10", "fixed_amount" => "1"} }
      let(:timestamp) { middle.ended_at }

      it "ignores the future override's event-sensitive options" do
        expect(cycle_usage_tracker.aggregate_only?(first)).to be(true)
        expect(cycle_usage_tracker.aggregate_only?(middle)).to be(false)
      end
    end
  end

  context "when an earlier rate has an event-sensitive option" do
    let(:first) do
      super().tap { it.rate_card_rate.rate_model = :percentage }
    end
    let(:first_properties) { {"rate" => "10", "free_units_per_events" => 1} }

    it "preserves per-segment pricing even when the later rate uses another model" do
      expect(segments.map { |segment| cycle_usage_tracker.aggregate_only?(segment) }).to eq([false, false])
    end
  end

  context "when the effective override is Graduated Percentage" do
    let(:second_model) { :graduated_percentage }
    let(:second_properties) do
      {"graduated_percentage_ranges" => [{"to_value" => nil, "rate" => "10", "flat_amount" => "1"}]}
    end

    it "prices the run once because a tier flat fee depends on units, not event count" do
      expect(cycle_usage_tracker.aggregate_only?(first)).to be(true)
    end
  end

  context "without segments" do
    let(:segments) { [] }

    it { is_expected.to be_empty }
  end

  context "with a single segment" do
    let(:segments) { [first] }

    %i[latest_agg count_agg sum_agg].each do |type|
      context "with a #{type} metric" do
        let(:aggregation_type) { type }

        it { is_expected.to be_empty }
      end
    end

    context "with a non-recurring weighted sum" do
      let(:aggregation_type) { :weighted_sum_agg }

      it "keeps the variation tracker for cycle-weighted pricing" do
        expect(cycle_usage_tracker).to be_a(Fees::ChargeService::Trackers::CycleCarryoverVariation)
      end
    end
  end

  context "with a unique count metric" do
    let(:aggregation_type) { :unique_count_agg }

    it { is_expected.to be_empty }
  end

  context "with the product catalog flag disabled" do
    let(:organization) { build(:organization, feature_flags: []) }

    it "tracks closing units for Latest" do
      expect(cycle_usage_tracker).to be_a(Fees::ChargeService::Trackers::CycleClosingUnits)
    end

    context "when a sum switches to tiered pricing" do
      let(:aggregation_type) { :sum_agg }

      it "carries units into the new tiers" do
        expect(cycle_usage_tracker).to be_a(Fees::ChargeService::Trackers::CycleCarryoverUnits)
      end
    end

    context "with a non-recurring weighted sum" do
      let(:aggregation_type) { :weighted_sum_agg }

      it "tracks variation across the segments" do
        expect(cycle_usage_tracker).to be_a(Fees::ChargeService::Trackers::CycleCarryoverVariation)
      end
    end
  end

  context "when each segment is billed independently" do
    let(:billing_scope) { :segment }

    it { is_expected.to be_empty }
  end

  context "when the rate card bills in advance" do
    let(:billing_timing) { :advance }

    it { is_expected.to be_empty }
  end

  context "when a sum switches to tiered pricing" do
    let(:aggregation_type) { :sum_agg }

    it { is_expected.to be_a(Fees::ChargeService::Trackers::CycleCarryoverUnits) }

    context "with a recurring balance" do
      let(:recurring) { true }

      it { is_expected.to be_empty }
    end

    context "with proration" do
      let(:proration) { true }

      it { is_expected.to be_empty }
    end
  end

  context "with a non-recurring weighted sum" do
    let(:aggregation_type) { :weighted_sum_agg }

    it "tracks variation rather than tier units" do
      expect(cycle_usage_tracker).to be_a(Fees::ChargeService::Trackers::CycleCarryoverVariation)
      expect(cycle_usage_tracker).to be_carryover_variation
      expect(cycle_usage_tracker.apply_carry_over?).to be(false)
    end

    context "with a recurring balance" do
      let(:recurring) { true }

      it { is_expected.to be_empty }
    end

    context "with segment scope" do
      let(:billing_scope) { :segment }

      it { is_expected.to be_empty }
    end
  end
end
