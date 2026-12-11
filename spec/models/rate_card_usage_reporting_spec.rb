# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateCardUsageReporting do
  subject(:quantities) { described_class.new(usage) }

  let(:metric) { build_stubbed(:max_billable_metric) }
  let(:product) { build_stubbed(:product, billable_metric: metric) }
  let(:rate_card) { build_stubbed(:rate_card, product:) }
  let(:contract_rate_card) { build_stubbed(:contract_rate_card, rate_card:) }
  let(:switch_at) { Time.utc(2027, 2, 15) }
  let(:timestamp) { switch_at }
  let(:second_started_at) { switch_at }
  let(:future_started_at) { Time.utc(2027, 2, 25) }
  let(:first_keys) { %w[region country] }
  let(:second_keys) { first_keys }
  let(:region) { {"region" => "EU", "country" => "FR"} }
  let(:second_group) { region }
  let(:old_fees) { [Fee.new(units: 10, total_aggregated_units: 10, events_count: 2, amount_cents: 1000, grouped_by: region)] }
  let(:new_fees) { [Fee.new(units: 10, total_aggregated_units: 10, events_count: 1, amount_cents: 300, grouped_by: second_group)] }
  let(:old_rate) { build_stubbed(:rate_card_rate, rate_properties: {"amount" => "1", "pricing_group_keys" => first_keys}) }
  let(:new_rate) do
    build_stubbed(:rate_card_rate, rate_model: :percentage,
      rate_properties: {"rate" => "10", "fixed_amount" => "2", "pricing_group_keys" => second_keys})
  end
  let(:future_rate) { build_stubbed(:rate_card_rate, rate_model: :standard, rate_properties: {"amount" => "4"}) }
  let(:slices) do
    [
      Billing::Segments::Slice.new(started_at: Time.utc(2027, 2, 1), ended_at: switch_at, rate: old_rate),
      Billing::Segments::Slice.new(started_at: second_started_at, ended_at: future_started_at, rate: new_rate),
      Billing::Segments::Slice.new(started_at: future_started_at, ended_at: Time.utc(2027, 3, 1), rate: future_rate)
    ]
  end
  let(:usage_segments) do
    slices.zip([old_fees, new_fees, []]).map do |slice, fees|
      billing_segment = build_stubbed(:billing_segment, contract_rate_card:, rate_card_rate: slice.rate,
        started_at: slice.started_at, ended_at: BillingSegment.inclusive_end(slice.ended_at))
      RateCardUsageSegment.new(billing_segment:, fees:)
    end
  end
  let(:obligation) { Billing::Obligation.new(cycle: nil, segments: slices, billing_at: nil, terms: nil, billable_metric: metric) }
  let(:usage) { RateCardUsage.new(contract_rate_card:, obligation:, rate_phase: nil, segments: usage_segments, timestamp:) }

  it "reports the closing quantity once without changing either fee or losing their observations" do
    expect(quantities).to have_attributes(units: 10, total_aggregated_units: 10, events_count: 3)
    expect(quantities.grouped_quantities).to eq(region => {units: 10, total_aggregated_units: 10, events_count: 3})
    expect(usage.fees.map { |fee| [fee.units, fee.events_count, fee.amount_cents] }).to eq([[10, 2, 1000], [10, 1, 300]])
  end

  context "when the same pricing group keys are reordered and repeated" do
    let(:second_keys) { %w[country region country] }

    it "still takes the quantity only from the last segment of the run" do
      expect(quantities).to have_attributes(units: 10, total_aggregated_units: 10, events_count: 3)
      expect(quantities.grouped_quantities).to eq(region => {units: 10, total_aggregated_units: 10, events_count: 3})
    end
  end

  context "when the pricing group key set changes" do
    let(:second_keys) { ["zone"] }
    let(:second_group) { {"zone" => "north"} }

    it "adds each run's closing quantities without merging its grouping" do
      expect(quantities).to have_attributes(units: 20, total_aggregated_units: 20, events_count: 3)
      expect(quantities.grouped_quantities).to eq(
        region => {units: 10, total_aggregated_units: 10, events_count: 2},
        second_group => {units: 10, total_aggregated_units: 10, events_count: 1}
      )
    end
  end

  context "when querying just before the next rate starts" do
    let(:timestamp) { switch_at - BillingSegment::MICROSECOND / 2 }
    let(:new_fees) { [] }

    it "uses the reached segment through its exclusive boundary" do
      expect(quantities).to have_attributes(units: 10, total_aggregated_units: 10, events_count: 2)
      expect(quantities.grouped_quantities).to eq(region => {units: 10, total_aggregated_units: 10, events_count: 2})
    end
  end

  context "with a gap between segments" do
    let(:second_started_at) { switch_at + 1.day }
    let(:timestamp) { second_started_at }

    it "starts a separate reporting run even when the keys are the same" do
      expect(quantities).to have_attributes(units: 20, total_aggregated_units: 20, events_count: 3)
      expect(quantities.grouped_quantities).to eq(region => {units: 20, total_aggregated_units: 20, events_count: 3})
    end

    context "when the query falls in the gap" do
      let(:timestamp) { switch_at + 1.hour }
      let(:new_fees) { [] }

      it "reports no closing quantity without losing the earlier fee's observations" do
        expect(quantities).to have_attributes(units: 0, total_aggregated_units: 0, events_count: 2)
        expect(quantities.grouped_quantities).to eq(region => {units: 0, total_aggregated_units: 0, events_count: 2})
      end
    end
  end

  it "reports no closing quantity before coverage or at or after its exclusive end" do
    final_end = slices.last.ended_at
    [slices.first.started_at - 1.second, final_end, final_end + 1.second].each do |at|
      outside_coverage = described_class.new(usage.with(timestamp: at))

      expect(outside_coverage).to have_attributes(units: 0, total_aggregated_units: 0, events_count: 3)
      expect(outside_coverage.grouped_quantities).to eq(region => {units: 0, total_aggregated_units: 0, events_count: 3})
    end
  end

  context "when the closing fee is empty after daily filtering" do
    let(:new_fees) { [Fee.new(units: 0, total_aggregated_units: 0, events_count: 0, amount_cents: 0, grouped_by: region)] }

    it "keeps the reached empty segment, not the future segment or the older quantity" do
      filtered = quantities.with_usage_only

      expect(filtered.segments).to eq([usage_segments.first, usage_segments.second.with(fees: [])])
      expect(filtered).to have_attributes(units: 0, total_aggregated_units: 0, events_count: 2, amount_cents: 1000)
      expect(filtered.grouped_quantities).to eq(region => {units: 0, total_aggregated_units: 0, events_count: 2})
    end
  end

  context "with recurring balances" do
    let(:metric_factory) { :sum_billable_metric }
    let(:metric) { build_stubbed(metric_factory, :recurring) }
    let(:second_group) { {"region" => "US"} }
    let(:old_fees) { [Fee.new(units: 6, total_aggregated_units: 9, events_count: 2, amount_cents: 600, grouped_by: region)] }

    %i[sum_billable_metric unique_count_billable_metric].each do |factory|
      context "with a #{factory.to_s.humanize.downcase}" do
        let(:metric_factory) { factory }

        it "uses the covering segment and keeps the historical group for its amount" do
          expect(quantities.quantity_totals).to eq(units: 10, total_aggregated_units: 10, events_count: 1)
          expect(quantities.grouped_quantities).to eq(
            region => {units: 0, total_aggregated_units: 0, events_count: 0},
            second_group => {units: 10, total_aggregated_units: 10, events_count: 1}
          )
        end
      end
    end

    context "when querying between a segment's adapted end and its raw exclusive end" do
      let(:timestamp) { switch_at - BillingSegment::MICROSECOND / 2 }
      let(:new_fees) { [] }

      it "takes coverage from the raw obligation" do
        expect(quantities.quantity_totals).to eq(units: 6, total_aggregated_units: 9, events_count: 2)
      end
    end

    context "when querying a coverage gap" do
      let(:second_started_at) { switch_at + 1.day }
      let(:timestamp) { switch_at + 1.hour }

      it "reports no quantities rather than falling back to an older fee" do
        expect(quantities.quantity_totals).to eq(units: 0, total_aggregated_units: 0, events_count: 0)
      end
    end

    it "reports no quantities before coverage or at its final exclusive end" do
      [slices.first.started_at - 1.second, slices.last.ended_at].each do |at|
        outside = described_class.new(usage.with(timestamp: at))

        expect(outside.quantity_totals).to eq(units: 0, total_aggregated_units: 0, events_count: 0)
      end
    end

    context "without usage segments" do
      let(:usage_segments) { [] }

      it "reports no quantities even if the obligation has coverage" do
        expect(quantities.quantity_totals).to eq(units: 0, total_aggregated_units: 0, events_count: 0)
        expect(quantities.grouped_quantities).to eq({})
      end
    end

    context "with a weighted sum metric" do
      let(:metric_factory) { :weighted_sum_billable_metric }

      it "adds units and events from every fee but takes balances from the covering segment" do
        expect(quantities.quantity_totals).to eq(units: 6 + 10, total_aggregated_units: 10, events_count: 2 + 1)
        expect(quantities.grouped_quantities).to eq(
          region => {units: 6, total_aggregated_units: 0, events_count: 2},
          second_group => {units: 10, total_aggregated_units: 10, events_count: 1}
        )
      end

      it "keeps additive quantities without reviving an active balance when the covering segment was filtered out" do
        retained = described_class.new(usage.with(segments: [usage_segments.first]))

        expect(retained.quantity_totals).to eq(units: 6, total_aggregated_units: 0, events_count: 2)
      end
    end
  end

  context "with a non-recurring sum" do
    let(:metric) { build_stubbed(:sum_billable_metric) }

    it "adds units, events and balances from all priced segments" do
      expect(quantities.quantity_totals).to eq(units: 20, total_aggregated_units: 20, events_count: 3)
    end
  end

  context "with a legacy recurring custom metric" do
    let(:metric) { build_stubbed(:billable_metric, :recurring, aggregation_type: :custom_agg) }

    it "still adds units, events and balances from all priced segments" do
      expect(quantities.quantity_totals).to eq(units: 20, total_aggregated_units: 20, events_count: 3)
    end
  end

  context "without a metric, as for a fixed product" do
    let(:metric) { nil }
    let(:product) { build_stubbed(:product, :fixed) }

    it "also adds quantities from all priced segments" do
      expect(quantities.quantity_totals).to eq(units: 20, total_aggregated_units: 20, events_count: 3)
    end
  end
end
