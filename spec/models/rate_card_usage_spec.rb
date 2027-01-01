# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateCardUsage do
  subject(:usage) do
    described_class.new(contract_rate_card:, obligation:, rate_phase: nil, segments: usage_segments, timestamp:)
  end

  let(:contract_rate_card) { build_stubbed(:contract_rate_card) }
  let(:obligation) { Billing::Obligation.new(cycle:, segments:, billing_at: nil, terms: nil, billable_metric:) }
  let(:billable_metric) { nil }
  let(:timestamp) { Time.utc(2027, 2, 15) }
  let(:cycle) { Billing::Cycle.new(index: 0, started_at: segments.first.started_at, ended_at: segments.last.ended_at, phase:, calendar: nil) }
  let(:phase) { Billing::Phase.new(code: nil, billing_interval_cycle_count: nil, rate_override:) }
  let(:rate_override) { nil }
  let(:segments) do
    [
      Billing::Segments::Slice.new(started_at: Time.utc(2027, 2, 1), ended_at: Time.utc(2027, 2, 15),
        rate: build_stubbed(:rate_card_rate, rate_properties: {"amount" => "2"})),
      Billing::Segments::Slice.new(started_at: Time.utc(2027, 2, 15), ended_at: Time.utc(2027, 3, 1, 0, 0, Rational(123456, 1_000_000)),
        rate: build_stubbed(:rate_card_rate, rate_properties: {"amount" => "5"}))
    ]
  end
  let(:fees) do
    [
      build_stubbed(:fee, units: BigDecimal("2.5"), events_count: 3, total_aggregated_units: 4, amount_cents: 250, taxes_amount_cents: 50),
      build_stubbed(:fee, units: BigDecimal(1), events_count: nil, amount_cents: 100, taxes_amount_cents: 20)
    ]
  end
  let(:segment_fees) { fees.map { [it] } }
  let(:usage_segments) do
    segments.zip(segment_fees).map do |segment, fees|
      billing_segment = build_stubbed(:billing_segment, contract_rate_card:, rate_card_rate: segment.rate,
        started_at: segment.started_at, ended_at: BillingSegment.inclusive_end(segment.ended_at))
      RateCardUsageSegment.new(billing_segment:, fees:)
    end
  end

  it "sums the fees of its segments" do
    expect(usage.fees).to eq(fees)
    expect(usage).to have_attributes(
      units: BigDecimal("3.5"), events_count: 3, total_aggregated_units: BigDecimal(4),
      amount_cents: 350, taxes_amount_cents: 70, rate_source: "rate"
    )
  end

  context "when the contract starts during the first segment" do
    let(:contract) { build_stubbed(:contract, started_at: Time.utc(2027, 2, 1, 14)) }
    let(:contract_rate_card) { build_stubbed(:contract_rate_card, contract:) }

    before { usage_segments.each { it.billing_segment.contract = contract } }

    it "starts its usage with the contract and its coverage with the segment" do
      expect(usage).to have_attributes(started_at: Time.utc(2027, 2, 1), usage_started_at: Time.utc(2027, 2, 1, 14))
    end
  end

  it "retains the selected obligation" do
    expect(usage.obligation).to eq(obligation)
  end

  context "with a fixed rate card" do
    let(:product) { build_stubbed(:product, :fixed) }
    let(:rate_card) { build_stubbed(:rate_card, product:) }
    let(:contract_rate_card) { build_stubbed(:contract_rate_card, rate_card:) }

    it "reports active units from the covering segment while retaining all fees" do
      usage_segments.first.billing_segment.units = 8
      usage_segments.last.billing_segment.units = 2
      expect(usage).to have_attributes(units: 2, amount_cents: 350)
      expect(usage.quantity_totals[:units]).to eq(2)
    end
  end

  it "exposes the complete coverage" do
    expect(usage).to have_attributes(
      started_at: Time.utc(2027, 2, 1), ended_at: Time.utc(2027, 3, 1, 0, 0, Rational(123455, 1_000_000))
    )
  end

  context "without fees" do
    let(:usage_segments) { [] }

    it "sums to zero, with decimal units" do
      expect(usage.units).to eq(BigDecimal(0))
      expect(usage.units).to be_a(BigDecimal)
      expect(usage).to have_attributes(events_count: 0, amount_cents: 0, taxes_amount_cents: 0)
      expect(usage.quantity_totals).to eq(units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0))
      expect(usage.grouped_quantities).to eq({})
    end
  end

  context "when a phase override prices the window" do
    let(:rate_override) { build_stubbed(:rate_override, rate_properties: {"amount" => "1"}) }

    it "names the override as its rate source" do
      expect(usage.rate_source).to eq("phase_override")
    end
  end

  context "with deferred cycle closing pricing and fees on both segments" do
    let(:billable_metric) { build_stubbed(:max_billable_metric) }
    let(:product) { build_stubbed(:product, billable_metric:) }
    let(:rate_card) { build_stubbed(:rate_card, product:) }
    let(:contract_rate_card) { build_stubbed(:contract_rate_card, rate_card:) }
    let(:region) { {"region" => "EU"} }
    let(:fees) do
      [
        Fee.new(units: 10, total_aggregated_units: 10, events_count: 2, amount_cents: 1000, grouped_by: region),
        Fee.new(units: 10, total_aggregated_units: 10, events_count: 1, amount_cents: 100, grouped_by: region)
      ]
    end

    it "reports the closing quantity once but retains both fees and their observations" do
      expect(usage.fees.map { |fee| [fee.units, fee.events_count, fee.amount_cents] }).to eq([[10, 2, 1000], [10, 1, 100]])
      expect(usage).to have_attributes(units: BigDecimal(10), total_aggregated_units: BigDecimal(10),
        events_count: 2 + 1, amount_cents: 1000 + 100)
      expect(usage.grouped_quantities).to eq(
        region => {units: BigDecimal(10), total_aggregated_units: BigDecimal(10), events_count: 2 + 1}
      )
    end
  end

  context "with recurring usage" do
    let(:billable_metric) { build_stubbed(:billable_metric, :recurring, aggregation_type: :sum_agg) }
    let(:first_fees) do
      [Fee.new(units: 28, events_count: 6, total_aggregated_units: 28, amount_cents: 2_800, taxes_amount_cents: 280, grouped_by: {})]
    end
    let(:second_fees) do
      [Fee.new(units: 32, events_count: 7, total_aggregated_units: 32, amount_cents: 6_400, taxes_amount_cents: 640, grouped_by: {})]
    end
    let(:segment_fees) { [first_fees, second_fees] }

    it "uses the new segment at its start for quantities and all segments for money" do
      expect(usage).to have_attributes(units: BigDecimal(32), events_count: 7, total_aggregated_units: BigDecimal(32))
      expect(usage).to have_attributes(amount_cents: 2_800 + 6_400, taxes_amount_cents: 280 + 640)
      expect(usage.grouped_quantities).to eq({} => {units: BigDecimal(32), events_count: 7, total_aggregated_units: BigDecimal(32)})
    end

    context "when querying immediately before the rate change" do
      let(:timestamp) { segments.second.started_at - BillingSegment::MICROSECOND / 2 }
      let(:second_fees) { [] }

      it "uses raw coverage beyond the adapted inclusive end and retains the future segment" do
        expect(usage).to have_attributes(units: BigDecimal(28), events_count: 6, total_aggregated_units: BigDecimal(28))
        expect(usage.segments.map(&:started_at)).to eq(segments.map(&:started_at))
        expect(usage.segments.second.fees).to be_empty
      end
    end

    it "does not fall back to older fees when the active segment is removed" do
      filtered = usage.with(segments: [usage_segments.first])

      expect(filtered).to have_attributes(units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0),
        amount_cents: 2_800, taxes_amount_cents: 280)
      expect(filtered.grouped_quantities).to eq({} => {units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0)})
    end

    context "with grouped reporting fees" do
      let(:europe) { {"region" => "EU"} }
      let(:united_states) { {"region" => "US"} }
      let(:second_fees) do
        [
          Fee.new(units: 20, events_count: 5, total_aggregated_units: 20, amount_cents: 4_000, taxes_amount_cents: 400, grouped_by: europe),
          Fee.new(units: 12, events_count: 2, total_aggregated_units: 12, amount_cents: 2_400, taxes_amount_cents: 240, grouped_by: united_states)
        ]
      end

      it "reports closing groups and keeps the historical group with zero quantities" do
        expect(usage.grouped_quantities).to eq(
          {} => {units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0)},
          europe => {units: BigDecimal(20), events_count: 5, total_aggregated_units: BigDecimal(20)},
          united_states => {units: BigDecimal(12), events_count: 2, total_aggregated_units: BigDecimal(12)}
        )
        expect(usage).to have_attributes(units: BigDecimal(20 + 12), events_count: 5 + 2,
          amount_cents: 2_800 + 4_000 + 2_400, taxes_amount_cents: 280 + 400 + 240)
      end
    end

    context "with weighted sum aggregation" do
      let(:billable_metric) { build_stubbed(:billable_metric, :recurring, aggregation_type: :weighted_sum_agg) }
      let(:group) { {"region" => "EU"} }
      let(:first_fees) do
        [Fee.new(units: 14, events_count: 6, total_aggregated_units: 28, amount_cents: 1_400, taxes_amount_cents: 140, grouped_by: group)]
      end
      let(:second_fees) do
        [Fee.new(units: 16, events_count: 1, total_aggregated_units: 32, amount_cents: 3_200, taxes_amount_cents: 320, grouped_by: group)]
      end

      it "sums units and events separately from the balance" do
        expect(usage).to have_attributes(units: BigDecimal(14 + 16), events_count: 6 + 1, total_aggregated_units: BigDecimal(32))
        expect(usage).to have_attributes(amount_cents: 1_400 + 3_200, taxes_amount_cents: 140 + 320)
        expect(usage.grouped_quantities).to eq(
          group => {units: BigDecimal(14 + 16), events_count: 6 + 1, total_aggregated_units: BigDecimal(32)}
        )
      end

      it "adds surviving units and events without falling back to an older balance" do
        filtered = usage.with(segments: [usage_segments.first])

        expect(filtered).to have_attributes(units: BigDecimal(14), events_count: 6, total_aggregated_units: BigDecimal(0),
          amount_cents: 1_400, taxes_amount_cents: 140)
        expect(filtered.grouped_quantities).to eq(
          group => {units: BigDecimal(14), events_count: 6, total_aggregated_units: BigDecimal(0)}
        )
      end
    end

    context "with empty reporting sources" do
      let(:second_fees) { [] }

      it "reports zero instead of falling back to fees from another segment" do
        expect(usage).to have_attributes(units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0),
          amount_cents: 2_800, taxes_amount_cents: 280)
      end
    end

    context "with zero-valued reporting fees" do
      let(:second_fees) { [Fee.new(units: 0, events_count: 0, total_aggregated_units: 0, amount_cents: 0, taxes_amount_cents: 0)] }

      it "reports zero instead of falling back to fees from another segment" do
        expect(usage).to have_attributes(units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0),
          amount_cents: 2_800, taxes_amount_cents: 280)
      end
    end

    context "with custom aggregation" do
      let(:billable_metric) { build_stubbed(:billable_metric, :recurring, aggregation_type: :custom_agg) }

      it "keeps all quantities additive" do
        expect(usage).to have_attributes(units: BigDecimal(28 + 32), events_count: 6 + 7, total_aggregated_units: BigDecimal(28 + 32))
      end
    end
  end
end
