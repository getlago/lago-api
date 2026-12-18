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

  def create_event(timestamp:, value: "1.0", metric: billable_metric, external_subscription_id: subscription.external_id)
    create(
      :clickhouse_events_enriched,
      organization:, customer:, subscription:, billable_metric: metric,
      timestamp:, value:, decimal_value: BigDecimal(value), external_subscription_id:
    )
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

  it "leaves out the events outside the windows, of other codes and of other subscriptions" do
    create_event(timestamp: from - 1.second)
    create_event(timestamp: from + 1.hour)
    create_event(timestamp: from + 5.minutes, metric: create(:sum_billable_metric, organization:))
    create_event(timestamp: from + 5.minutes, external_subscription_id: "other")

    expect(rows).to be_empty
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
