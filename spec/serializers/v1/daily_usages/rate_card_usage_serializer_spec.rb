# frozen_string_literal: true

require "rails_helper"

RSpec.describe V1::DailyUsages::RateCardUsageSerializer do
  subject(:payload) { described_class.new(usage).serialize }

  let(:usage) do
    RateCardUsage.new(contract_rate_card:, obligation:, rate_phase: nil,
      segments: [RateCardUsageSegment.new(billing_segment:, fees:)], timestamp: BillingSegment.inclusive_end(segments.last.ended_at))
  end
  let(:segments) do
    [Billing::Segments::Slice.new(started_at: Time.zone.parse("2027-02-01T00:00:00Z"),
      ended_at: Time.zone.parse("2027-03-01T00:00:00Z"), rate: billing_segment.rate_card_rate)]
  end
  let(:cycle) do
    Billing::Cycle.new(index: 0, started_at: segments.first.started_at, ended_at: segments.last.ended_at,
      phase: Billing::Phase.default, calendar: nil)
  end
  let(:obligation) do
    Billing::Obligation.new(cycle:, segments:, billing_at: Time.zone.parse("2027-03-01T00:00:00Z"), terms: nil, billable_metric:)
  end
  let(:customer) { build_stubbed(:customer, timezone: "UTC") }
  let(:billable_metric) { build_stubbed(:billable_metric, code: "api_calls", name: "API calls", aggregation_type: "sum_agg") }
  let(:product) { build_stubbed(:product, billable_metric:, code: "api") }
  let(:billable_metric_filter) do
    build_stubbed(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu-west eu-east us])
  end
  let(:product_filter) do
    build(:product_filter, id: SecureRandom.uuid, product:, code: "eu").tap do |filter|
      filter.values = %w[eu-west eu-east].map do |value|
        build(:product_filter_value, product_filter: filter, billable_metric_filter:, value:)
      end
    end
  end
  let(:rate_card) { build_stubbed(:rate_card, product:, product_filter:, code: "api_monthly", currency: "EUR") }
  let(:billing_timezone) { nil }
  let(:contract_rate_card) do
    build_stubbed(:contract_rate_card, rate_card:, billing_timezone:, contract: build_stubbed(:contract, customer:))
  end
  let(:billing_segment) do
    build_stubbed(
      :billing_segment,
      contract_rate_card:,
      started_at: Time.zone.parse("2027-02-01"),
      ended_at: BillingSegment.inclusive_end(Time.zone.parse("2027-03-01")),
      rate_card_rate: build_stubbed(:rate_card_rate, rate_card:, rate_model: "standard")
    )
  end
  let(:fees) do
    [
      build_stubbed(:fee, units: BigDecimal("2.5"), total_aggregated_units: BigDecimal("2.5"), events_count: 3,
        amount_cents: 500, taxes_amount_cents: 0, grouped_by: {"region" => "eu-west"}),
      build_stubbed(:fee, units: BigDecimal(1), total_aggregated_units: BigDecimal(1), events_count: 1,
        amount_cents: 200, taxes_amount_cents: 0, grouped_by: {"region" => "eu-east"})
    ]
  end

  let(:expected_rate_model) { "standard" }
  let(:expected_issuing_date) { "2027-03-01" }
  let(:expected_payload) do
    {
      from_datetime: Time.zone.parse("2027-02-01T00:00:00Z"),
      to_datetime: BillingSegment.inclusive_end(Time.zone.parse("2027-03-01T00:00:00Z")),
      issuing_date: expected_issuing_date,
      currency: "EUR",
      amount_cents: 700, # 500 + 200
      total_amount_cents: 700,
      taxes_amount_cents: 0,
      lago_invoice_id: nil,
      charges_usage: [
        {
          units: "3.5", # 2.5 + 1
          total_aggregated_units: "3.5",
          events_count: 4,
          amount_cents: 700,
          pricing_unit_details: nil,
          amount_currency: "EUR",
          contract_rate_card: {lago_id: contract_rate_card.id},
          rate_card: {lago_id: rate_card.id, code: "api_monthly", rate_model: expected_rate_model},
          product: {lago_id: product.id, code: "api"},
          product_filter: {lago_id: product_filter.id, code: "eu", values: {"region" => %w[eu-west eu-east]}},
          billable_metric: {lago_id: billable_metric.id, name: "API calls", code: "api_calls", aggregation_type: "sum_agg"},
          filters: [],
          grouped_usage: [
            {
              units: "2.5",
              total_aggregated_units: "2.5",
              events_count: 3,
              amount_cents: 500,
              pricing_unit_details: nil,
              grouped_by: {"region" => "eu-west"},
              filters: []
            },
            {
              units: "1.0",
              total_aggregated_units: "1.0",
              events_count: 1,
              amount_cents: 200,
              pricing_unit_details: nil,
              grouped_by: {"region" => "eu-east"},
              filters: []
            }
          ]
        }
      ]
    }
  end

  it "serializes the usage with one entry named by its rate card and product" do
    expect(payload).to eq(expected_payload)
  end

  context "with multiple priced segments" do
    let(:expected_rate_model) { "package" }
    let(:second_segment) do
      build_stubbed(:billing_segment, contract_rate_card:,
        started_at: Time.zone.parse("2027-02-07"), ended_at: billing_segment.ended_at,
        rate_card_rate: build_stubbed(:rate_card_rate, rate_card:, rate_model: "package"))
    end
    let(:segments) do
      [
        Billing::Segments::Slice.new(started_at: billing_segment.started_at,
          ended_at: second_segment.started_at, rate: billing_segment.rate_card_rate),
        Billing::Segments::Slice.new(started_at: second_segment.started_at,
          ended_at: Time.zone.parse("2027-03-01"), rate: second_segment.rate_card_rate)
      ]
    end
    let(:usage) do
      super().with(segments: [
        RateCardUsageSegment.new(billing_segment:, fees: [fees.first]),
        RateCardUsageSegment.new(billing_segment: second_segment, fees: [fees.last])
      ])
    end

    it "serializes the latest segment's rate model with usage from both segments" do
      expect(payload).to eq(expected_payload)
    end
  end

  context "when the card stores a billing timezone other than the customer's" do
    let(:billing_timezone) { "America/New_York" }
    # Billed at 2027-03-01T00:00Z, 19:00 on Feb 28 in New York.
    let(:expected_issuing_date) { "2027-02-28" }

    it "renders the issuing date on the card's day" do
      expect(payload).to eq(expected_payload)
    end
  end

  context "when the customer timezone changed after the card stored its own" do
    let(:customer) { build_stubbed(:customer, timezone: "America/New_York") }
    let(:billing_timezone) { "UTC" }

    it "keeps the issuing date on the card's day" do
      expect(payload).to eq(expected_payload)
    end
  end

  context "when the card has no stored billing timezone" do
    let(:customer) { build_stubbed(:customer, timezone: "America/New_York") }
    # The customer's day, as before the card stored a timezone: 19:00 on Feb 28 in New York.
    let(:expected_issuing_date) { "2027-02-28" }

    it "renders the issuing date on the customer's day" do
      expect(payload).to eq(expected_payload)
    end
  end

  context "with many fee groups" do
    let(:fees) do
      Array.new(24) do |index|
        Fee.new(units: 1, total_aggregated_units: 1, events_count: 1, amount_cents: 100, taxes_amount_cents: 0,
          grouped_by: {"region" => index.to_s})
      end
    end
    let(:grouped_by_reads) { [] }
    let(:units_reads) { [] }

    before do
      fees.each do |fee|
        allow(fee).to receive(:grouped_by).and_wrap_original do |original|
          grouped_by_reads << fee
          original.call
        end
        allow(fee).to receive(:units).and_wrap_original do |original|
          units_reads << fee
          original.call
        end
      end
    end

    it "reads group keys in a bounded number of passes over the fees" do
      expect(payload[:charges_usage].sole[:grouped_usage].size).to eq(fees.size)
      expect(grouped_by_reads.size).to be <= 6 * fees.size
    end

    it "reads fee units once for card totals and once for grouped usage" do
      expect(payload[:charges_usage].sole.slice(:units, :total_aggregated_units, :events_count))
        .to eq(units: "24.0", total_aggregated_units: "24.0", events_count: 24)
      expect(units_reads).to eq(fees * 2)
    end
  end

  context "with closing recurring quantities" do
    let(:billable_metric) { super().tap { |metric| metric.recurring = true } }
    let(:billing_segment) { super().tap { |segment| segment.ended_at = BillingSegment.inclusive_end(Time.zone.parse("2027-02-15")) } }
    let(:closing_billing_segment) do
      build_stubbed(:billing_segment, contract_rate_card:, rate_card_rate: billing_segment.rate_card_rate,
        started_at: Time.zone.parse("2027-02-15"), ended_at: BillingSegment.inclusive_end(Time.zone.parse("2027-03-01")))
    end
    let(:segments) do
      [
        Billing::Segments::Slice.new(started_at: Time.zone.parse("2027-02-01"),
          ended_at: Time.zone.parse("2027-02-15"), rate: billing_segment.rate_card_rate),
        Billing::Segments::Slice.new(started_at: Time.zone.parse("2027-02-15"),
          ended_at: Time.zone.parse("2027-03-01"), rate: billing_segment.rate_card_rate)
      ]
    end
    let(:closing_fees) do
      [
        build_stubbed(:fee, units: BigDecimal(0), total_aggregated_units: BigDecimal(0), events_count: 5,
          amount_cents: 0, taxes_amount_cents: 0, grouped_by: {"region" => "eu-west"}),
        build_stubbed(:fee, units: BigDecimal(1), total_aggregated_units: BigDecimal(1), events_count: 1,
          amount_cents: 0, taxes_amount_cents: 0, grouped_by: {"region" => "eu-central"})
      ]
    end
    let(:usage) do
      super().with(
        segments: [
          RateCardUsageSegment.new(billing_segment:, fees:),
          RateCardUsageSegment.new(billing_segment: closing_billing_segment, fees: closing_fees)
        ]
      )
    end

    it "uses closing quantities for new and existing groups without dropping earlier amounts" do
      expect(payload).to eq(
        from_datetime: Time.zone.parse("2027-02-01T00:00:00Z"),
        to_datetime: BillingSegment.inclusive_end(Time.zone.parse("2027-03-01T00:00:00Z")),
        issuing_date: "2027-03-01",
        currency: "EUR",
        amount_cents: 700,
        total_amount_cents: 700,
        taxes_amount_cents: 0,
        lago_invoice_id: nil,
        charges_usage: [
          {
            units: "1.0",
            total_aggregated_units: "1.0",
            events_count: 6,
            amount_cents: 700,
            pricing_unit_details: nil,
            amount_currency: "EUR",
            contract_rate_card: {lago_id: contract_rate_card.id},
            rate_card: {lago_id: rate_card.id, code: "api_monthly", rate_model: "standard"},
            product: {lago_id: product.id, code: "api"},
            product_filter: {lago_id: product_filter.id, code: "eu", values: {"region" => %w[eu-west eu-east]}},
            billable_metric: {lago_id: billable_metric.id, name: "API calls", code: "api_calls", aggregation_type: "sum_agg"},
            filters: [],
            grouped_usage: [
              {
                units: "0.0",
                total_aggregated_units: "0.0",
                events_count: 5,
                amount_cents: 500,
                pricing_unit_details: nil,
                grouped_by: {"region" => "eu-west"},
                filters: []
              },
              {
                units: "0.0",
                total_aggregated_units: "0.0",
                events_count: 0,
                amount_cents: 200,
                pricing_unit_details: nil,
                grouped_by: {"region" => "eu-east"},
                filters: []
              },
              {
                units: "1.0",
                total_aggregated_units: "1.0",
                events_count: 1,
                amount_cents: 0,
                pricing_unit_details: nil,
                grouped_by: {"region" => "eu-central"},
                filters: []
              }
            ]
          }
        ]
      )
    end
  end
end
