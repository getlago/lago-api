# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::RawWindowsScan, clickhouse: {clean_before: true} do
  subject(:rows) { described_class.new(subscription:, charges:, windows:).rows }

  let(:organization) { create(:organization, clickhouse_events_store: true) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:) }
  let(:billable_metric) { create(:sum_billable_metric, organization:) }
  let(:charge) { create(:standard_charge, plan:, billable_metric:) }
  let(:charges) { [charge] }

  let(:from) { Time.current.beginning_of_day - 1.day }
  let(:windows) { [described_class::Window.new(from:, before: from + 1.hour)] }

  def create_event(timestamp:, value: "1.0", metric: billable_metric, external_subscription_id: subscription.external_id, **attributes)
    create(
      :clickhouse_events_enriched,
      organization:, customer:, subscription:, billable_metric: metric,
      timestamp:, value:, decimal_value: value && BigDecimal(value), external_subscription_id:, **attributes
    )
  end

  def units_by_charge
    rows.to_h { [it[:charge_id], it[:units]] }
  end

  it "aggregates the events of the windows, per charge and filter" do
    create_event(timestamp: from, value: "2.0")
    create_event(timestamp: from + 30.minutes, value: "3.0")

    expect(rows).to eq(
      [
        {
          charge_id: charge.id,
          charge_filter_id: "",
          groups: {},
          aggregation_type: "sum",
          units: BigDecimal("5.0"),
          last_event_at: from + 30.minutes,
          events_count: 2,
          precise_total_amount_cents: BigDecimal(0)
        }
      ]
    )
  end

  it "leaves out the events outside the windows, of other codes, subscriptions and organizations" do
    create_event(timestamp: from - 1.second)
    create_event(timestamp: from + 1.hour)
    create_event(timestamp: from + 5.minutes, metric: create(:sum_billable_metric, organization:))
    create_event(timestamp: from + 5.minutes, external_subscription_id: "other")
    # External ids are unique per organization only.
    create_event(timestamp: from + 5.minutes, organization_id: create(:organization).id)

    expect(rows).to be_empty
  end

  it "reads one copy of an event sent twice" do
    create_event(timestamp: from, value: "2.0", transaction_id: "tr_1")
    create_event(timestamp: from, value: "2.0", transaction_id: "tr_1")

    expect(rows.sole[:units]).to eq(BigDecimal("2.0"))
  end

  context "with charges of each aggregation type" do
    let(:count_charge) { create(:standard_charge, plan:, billable_metric: create(:billable_metric, organization:, aggregation_type: "count_agg")) }
    let(:max_charge) { create(:standard_charge, plan:, billable_metric: create(:max_billable_metric, organization:)) }
    let(:latest_charge) { create(:standard_charge, plan:, billable_metric: create(:latest_billable_metric, organization:)) }
    let(:charges) { [count_charge, max_charge, latest_charge] }

    it "answers each charge by its own type" do
      [count_charge, max_charge, latest_charge].each do |target|
        create_event(timestamp: from + 1.minute, value: "9.0", metric: target.billable_metric)
        create_event(timestamp: from + 2.minutes, value: "4.0", metric: target.billable_metric)
      end

      expect(units_by_charge).to eq(
        count_charge.id => BigDecimal(2),
        max_charge.id => BigDecimal("9.0"),
        latest_charge.id => BigDecimal("4.0")
      )
    end

    it "keeps the max of the events holding a value" do
      create_event(timestamp: from + 1.minute, value: "-3.0", metric: max_charge.billable_metric)
      create_event(timestamp: from + 2.minutes, value: nil, metric: max_charge.billable_metric)

      expect(units_by_charge[max_charge.id]).to eq(BigDecimal("-3.0"))
    end
  end

  context "with charges sharing a code" do
    let(:other_charge) { create(:standard_charge, plan:, billable_metric:) }
    let(:charges) { [charge, other_charge] }

    it "counts the events in both" do
      create_event(timestamp: from, value: "2.0")

      expect(units_by_charge).to eq(charge.id => BigDecimal("2.0"), other_charge.id => BigDecimal("2.0"))
    end
  end

  context "with a grouped charge next to an ungrouped one" do
    let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "1", pricing_group_keys: ["user"]}) }
    let(:other_charge) { create(:standard_charge, plan:, billable_metric: create(:sum_billable_metric, organization:)) }
    let(:charges) { [charge, other_charge] }

    it "splits only the grouped charge by its key" do
      create_event(timestamp: from, value: "2.0", properties: {"user" => "a"})
      create_event(timestamp: from, value: "3.0", properties: {"user" => "b"})
      create_event(timestamp: from, value: "4.0", metric: other_charge.billable_metric, properties: {"user" => "a"})
      create_event(timestamp: from, value: "5.0", metric: other_charge.billable_metric, properties: {"user" => "b"})

      expect(rows.map { [it[:charge_id], it[:groups], it[:units]] }).to match_array(
        [
          [charge.id, {"user" => "a"}, BigDecimal("2.0")],
          [charge.id, {"user" => "b"}, BigDecimal("3.0")],
          [other_charge.id, {}, BigDecimal("9.0")]
        ]
      )
    end
  end

  context "with charge filters" do
    let(:metric_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
    let(:eu_filter) { create(:charge_filter, charge:) }

    before { create(:charge_filter_value, charge_filter: eu_filter, values: ["eu"], billable_metric_filter: metric_filter) }

    it "attributes each event to the filter it matches, the others to the default bucket" do
      create_event(timestamp: from, value: "2.0", properties: {"region" => "eu"})
      create_event(timestamp: from, value: "3.0", properties: {"region" => "us"})
      create_event(timestamp: from, value: "4.0")

      expect(rows.map { [it[:charge_filter_id], it[:units]] })
        .to match_array([[eu_filter.id, BigDecimal("2.0")], ["", BigDecimal("7.0")]])
    end
  end

  context "with whitespace inside a filter value" do
    let(:metric_filter) { create(:billable_metric_filter, billable_metric:, key: "model", values: ["gpt  4", "gpt 4"]) }
    let(:double_space_filter) { create(:charge_filter, charge:) }

    before do
      create(:charge_filter_value, charge_filter: double_space_filter, values: ["gpt  4"], billable_metric_filter: metric_filter)
    end

    it "matches the value as written" do
      create_event(timestamp: from, value: "2.0", properties: {"model" => "gpt  4"})
      create_event(timestamp: from, value: "3.0", properties: {"model" => "gpt 4"})

      expect(rows.map { [it[:charge_filter_id], it[:units]] })
        .to match_array([[double_space_filter.id, BigDecimal("2.0")], ["", BigDecimal("3.0")]])
    end
  end

  context "with whitespace inside the external id of the subscription" do
    let(:subscription) { create(:subscription, organization:, customer:, plan:, external_id: "sub  1\u00A02") }

    it "reads its events" do
      create_event(timestamp: from, value: "2.0")

      expect(rows.sole[:units]).to eq(BigDecimal("2.0"))
    end
  end

  context "when asked whether the scans would be too large" do
    subject(:too_large) { described_class.new(subscription:, charges:, windows:).too_large? }

    # Two scans of one pricing bucket each.
    before do
      stub_const("#{described_class}::FILTERS_PER_SCAN", 1)
      stub_const("#{described_class}::MAX_SCANS", 2)
    end

    context "with as many pricing buckets as the scans hold" do
      let(:charges) { [charge, create(:standard_charge, plan:, billable_metric:)] }

      it { is_expected.to be(false) }
    end

    context "with one pricing bucket more" do
      # The filter adds a pricing bucket next to the charge's default one: 3 in all.
      let(:metric_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu]) }
      let(:charges) { [charge, create(:standard_charge, plan:, billable_metric:)] }

      before do
        create(:charge_filter_value, charge_filter: create(:charge_filter, charge:), values: ["eu"], billable_metric_filter: metric_filter)
      end

      it { is_expected.to be(true) }
    end
  end

  context "with a window ending at an included instant" do
    let(:windows) do
      [
        described_class::Window.new(from:, before: from + 15.minutes),
        described_class::Window.new(from: from + 2.hours, to: from + 3.hours)
      ]
    end

    it "reads each window, its end included" do
      create_event(timestamp: from + 3.hours, value: "4.0")
      create_event(timestamp: from + 1.hour, value: "100.0")

      expect(rows.sole[:units]).to eq(BigDecimal("4.0"))
    end
  end

  context "with more charges than a batch holds" do
    let(:charges) do
      Array.new(described_class::FILTERS_PER_SCAN + 1) do
        create(:standard_charge, plan:, billable_metric: create(:billable_metric, organization:, aggregation_type: "count_agg"))
      end
    end

    it "reads them in batches" do
      create_event(timestamp: from, metric: charges.first.billable_metric)
      create_event(timestamp: from, metric: charges.last.billable_metric)

      expect(rows.map { [it[:charge_id], it[:units]] })
        .to match_array([[charges.first.id, BigDecimal(1)], [charges.last.id, BigDecimal(1)]])
    end
  end

  context "without windows" do
    let(:windows) { [] }

    it { is_expected.to eq([]) }
  end
end
