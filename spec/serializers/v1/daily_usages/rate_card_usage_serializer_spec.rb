# frozen_string_literal: true

require "rails_helper"

RSpec.describe V1::DailyUsages::RateCardUsageSerializer do
  subject(:payload) { described_class.new(usage).serialize }

  let(:usage) { RateCardUsage.new(contract_rate_card:, obligation:, rate_phase: nil, segments: usage_segments) }
  let(:usage_segments) do
    segments.zip(segment_fees).map do |segment, fees|
      RateCardUsageSegment.new(
        billing_segment: build_stubbed(:billing_segment, contract_rate_card:, rate_card_rate: segment.rate,
          started_at: segment.started_at, ended_at: BillingSegment.inclusive_end(segment.ended_at)),
        fees:
      )
    end
  end
  let(:segments) do
    [Billing::Segments::Slice.new(started_at: Time.zone.parse("2027-02-01T00:00:00Z"),
      ended_at: Time.zone.parse("2027-03-01T00:00:00Z"), rate: standard_rate)]
  end
  let(:cycle) do
    Billing::Cycle.new(index: 0, started_at: segments.first.started_at, ended_at: segments.last.ended_at,
      phase: Billing::Phase.default, calendar: nil)
  end
  let(:obligation) { Billing::Obligation.new(cycle:, segments:, billing_at: Time.zone.parse("2027-03-01T00:00:00Z"), terms: nil) }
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
  let(:standard_rate) { build_stubbed(:rate_card_rate, rate_card:, rate_model: "standard") }
  let(:fees) do
    [
      build_stubbed(:fee, units: BigDecimal("2.5"), total_aggregated_units: BigDecimal("2.5"), events_count: 3,
        amount_cents: 500, taxes_amount_cents: 0, grouped_by: {"region" => "eu-west"}),
      build_stubbed(:fee, units: BigDecimal(1), total_aggregated_units: BigDecimal(1), events_count: 1,
        amount_cents: 200, taxes_amount_cents: 0, grouped_by: {"region" => "eu-east"})
    ]
  end
  let(:segment_fees) { [fees] }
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
    let(:segments) do
      [
        Billing::Segments::Slice.new(started_at: Time.zone.parse("2027-02-01T00:00:00Z"),
          ended_at: Time.zone.parse("2027-02-07T00:00:00Z"), rate: standard_rate),
        Billing::Segments::Slice.new(started_at: Time.zone.parse("2027-02-07T00:00:00Z"),
          ended_at: Time.zone.parse("2027-03-01T00:00:00Z"),
          rate: build_stubbed(:rate_card_rate, rate_card:, rate_model: "package"))
      ]
    end
    let(:segment_fees) { fees.map { |fee| [fee] } }
    let(:expected_rate_model) { "package" }

    it "serializes the latest segment's rate model with usage from both segments" do
      expect(payload).to eq(expected_payload)
    end
  end

  context "when the card stores a billing timezone other than the customer's" do
    let(:customer) { build_stubbed(:customer, timezone: "UTC") }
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
end
