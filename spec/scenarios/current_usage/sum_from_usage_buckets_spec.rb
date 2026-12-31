# frozen_string_literal: true

require "rails_helper"

describe "Sum current usage from usage buckets", clickhouse: true, transaction: false do
  include_context "with realtime usage availability"

  let(:organization) do
    create(:organization, :serving_realtime_usage, webhook_url: nil, clickhouse_events_store: true, feature_flags: %w[realtime_usage])
  end
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:plan) { create(:plan, organization:, amount_cents: 0, interval: "monthly") }
  let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "amount") }
  let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "1"}) }

  def subscription
    customer.subscriptions.sole
  end

  # `bucketed: false` is an event the pipeline did not write to the buckets
  def send_event(amount, at:, bucketed: true)
    travel_to(at) do
      create_clickhouse_event(
        code: billable_metric.code,
        external_subscription_id: customer.external_id,
        transaction_id: SecureRandom.uuid,
        timestamp: at,
        properties: {amount:},
        decimal_value: amount.to_d,
        enriched_at: Time.current
      )
      write_bucket(amount, timestamp: at) if bucketed
    end
  end

  def write_bucket(amount, timestamp:)
    create(
      :clickhouse_usage_bucket,
      organization:, customer:, subscription:, billable_metric:, charge:,
      bucket: RealtimeUsage.floor_to_bucket(timestamp),
      grouped_by: "{}",
      aggregation_type: "sum",
      units: amount.to_s,
      events_count: 1,
      last_event_at: timestamp,
      last_ingested_at: Time.current
    )
  end

  def usage_at(time)
    usage = travel_to(time) { fetch_current_usage(customer:, subscription:) }[:customer_usage][:charges_usage].sole

    {amount_cents: usage[:amount_cents], units: BigDecimal(usage[:units]), events_count: usage[:events_count]}
  end

  context "with events sent before the buckets are complete" do
    it "adds the events the buckets missed to the buckets" do
      # Started through the API at 00:00, so the buckets are complete from 00:15: 00:00 plus the 15 min
      # margin, on a wall.
      travel_to(Time.utc(2026, 3, 1)) do
        charge
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
      end
      send_event(4, at: Time.utc(2026, 3, 1, 0, 5), bucketed: false) # before the wall, missed by the pipeline
      send_event(10, at: Time.utc(2026, 3, 5))
      send_event(1, at: Time.utc(2026, 3, 6), bucketed: false) # not in the buckets yet

      expect(usage_at(Time.utc(2026, 3, 10))).to eq(
        amount_cents: (4 + 10) * 100, # the 1 of 6 March is left out: the buckets answer after the wall
        units: BigDecimal(4 + 10),
        events_count: 2
      )
    end
  end
end
