# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::CompareContractUsageService, clickhouse: {clean_before: true} do
  subject(:comparison) { described_class.call(contract:, timestamp:) }

  include_context "with realtime usage availability"

  let(:organization) do
    create(:organization, clickhouse_events_store: true, feature_flags: %w[product_catalog])
  end
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
  let(:timestamp) { Time.zone.parse("2027-02-10 12:00:00") }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
  let(:product) { create(:product, :metered, organization:, billable_metric:) }
  let(:billing_timing) { :arrears }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing:, currency: "EUR") }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end
  let(:bucket_units) { "3.0" }

  before do
    ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
    allow_any_instance_of(described_class).to receive(:sleep) # rubocop:disable RSpec/AnyInstance
    contract_rate_card
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"),
      rate_properties: {"amount" => "2"})

    3.times do |index|
      create(:clickhouse_product_events_enriched, organization:, external_contract_id: contract.external_id,
        code: billable_metric.code, timestamp: Time.zone.parse("2027-02-05") + index.minutes, properties: {}, value: "1")
    end
    create(:clickhouse_product_usage_bucket, contract:, product:, aggregation_type: "count",
      bucket: Time.zone.parse("2027-02-05"), last_event_at: Time.zone.parse("2027-02-05 00:02"),
      units: bucket_units, events_count: bucket_units.to_i)
  end

  after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

  it "compares the segment the buckets serve, with the realtime flag off" do
    expect(comparison).to be_success
    expect(comparison).to have_attributes(eligible_segments_count: 1, served_segments_count: 1, rechecked: false)
    expect(comparison.rows.sole).to have_attributes(
      contract_rate_card_id: contract_rate_card.id,
      segment_started_at: Time.zone.parse("2027-02-01"),
      bucket_units: 3, events_units: 3, bucket_amount_cents: 600, events_amount_cents: 600,
      bucket_events_count: 3, events_events_count: 3
    )
    expect(comparison.differences).to be_empty
  end

  context "when the buckets disagree with the events" do
    let(:bucket_units) { "5.0" }

    it "reports the difference after comparing once more" do
      expect(comparison.rechecked).to be(true)
      expect(comparison.differences.sole).to have_attributes(bucket_units: 5, events_units: 3)
    end
  end

  context "with a card the buckets cannot price" do
    let(:billing_timing) { :advance }

    it "compares nothing, as both runs would read the events" do
      expect(comparison).to have_attributes(eligible_segments_count: 0, served_segments_count: 0, rows: [])
    end
  end

  context "when clickhouse fails to read the buckets" do
    before do
      allow(Clickhouse::ProductUsageBucket).to receive(:where).and_raise(ActiveRecord::ConnectionNotEstablished)
      allow(Sentry).to receive(:capture_exception)
    end

    it "fails rather than comparing the events with themselves" do
      expect(comparison).to be_failure
      expect(comparison.error.code).to eq("usage_buckets_read_failure")
    end
  end
end
