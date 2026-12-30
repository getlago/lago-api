# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::FetchBucketsService, clickhouse: {clean_before: true} do
  subject(:fetch) { described_class.call(subscription:, boundaries:, charges:) }

  include_context "with realtime usage availability"

  let(:organization) do
    create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage"])
  end
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:, started_at: 2.months.ago) }
  let(:billable_metric) { create(:sum_billable_metric, organization:) }
  let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "1", pricing_group_keys: ["region"]}, created_at: 3.months.ago) }
  let(:charges) { [charge] }

  let(:from_datetime) { Time.current.beginning_of_day - 1.day }
  let(:to_datetime) { from_datetime + 1.month }

  let(:boundaries) do
    BillingPeriodBoundaries.new(
      from_datetime:,
      to_datetime:,
      charges_from_datetime: from_datetime,
      charges_to_datetime: to_datetime,
      charges_duration: 30,
      timestamp: Time.current
    )
  end

  def create_bucket(bucket:, units: "10.0", events_count: 2, grouped_by: "{}", charge_filter_id: "", billed_charge: nil, **attributes)
    create(
      :clickhouse_usage_bucket,
      organization:, customer:, subscription:, billable_metric:,
      charge: billed_charge || charge,
      bucket:, units:, events_count:, grouped_by:, charge_filter_id:,
      aggregation_type: stream_aggregation_type(billable_metric),
      last_event_at: bucket,
      **attributes
    )
  end

  # The stream writes the events processor's names, `max` where the metric has `max_agg`.
  def stream_aggregation_type(metric)
    metric.aggregation_type.delete_suffix("_agg")
  end

  def capture_queries
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_, _, _, _, payload|
      queries << payload[:sql]
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  describe "#call" do
    it "sums every bucket of the window into the charge totals" do
      create_bucket(bucket: from_datetime, units: "10.0", events_count: 2)
      create_bucket(bucket: from_datetime + 15.minutes, units: "5.5", events_count: 1)
      create_bucket(bucket: to_datetime + 15.minutes, units: "99.0", events_count: 9)

      totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

      expect(totals.value).to eq(BigDecimal("15.5"))
      expect(totals.events_count).to eq(3)
    end

    it "reads with FINAL, so a re-upserted bucket is not counted twice" do
      create_bucket(bucket: from_datetime, units: "10.0", events_count: 2)
      create_bucket(bucket: from_datetime, units: "12.0", events_count: 3)

      totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

      expect(totals.value).to eq(BigDecimal("12.0"))
      expect(totals.events_count).to eq(3)
    end

    it "ignores the buckets the sink marked as deleted" do
      create_bucket(bucket: from_datetime, units: "10.0", events_count: 2)
      create_bucket(bucket: from_datetime + 15.minutes, units: "7.0", events_count: 1, is_deleted: 1)

      totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

      expect(totals.value).to eq(BigDecimal("10.0"))
    end

    it "keys the totals by charge filter" do
      charge_filter = create(:charge_filter, charge:)
      create_bucket(bucket: from_datetime, units: "10.0", events_count: 2)
      create_bucket(bucket: from_datetime, units: "3.0", events_count: 1, charge_filter_id: charge_filter.id)

      usage_buckets = fetch.usage_buckets

      expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "").value).to eq(BigDecimal("10.0"))
      expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: charge_filter.id).value).to eq(BigDecimal("3.0"))
    end

    context "with grouped buckets" do
      it "returns one result per group, and the total across them" do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime + 15.minutes, units: "4.0", events_count: 1, grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime, units: "1.0", events_count: 1, grouped_by: {"region" => "us"}.to_json)

        usage_buckets = fetch.usage_buckets
        grouped = usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "")

        expect(grouped.map { [it.groups, it.value, it.events_count] }).to match_array(
          [
            [{"region" => "eu"}, BigDecimal("14.0"), 3],
            [{"region" => "us"}, BigDecimal("1.0"), 1]
          ]
        )
        expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "").value).to eq(BigDecimal("15.0"))
      end

      it "normalizes the absent group value to nil, as the events store returns it" do
        create_bucket(bucket: from_datetime, units: "2.0", events_count: 1, grouped_by: {"region" => ""}.to_json)

        grouped = fetch.usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "")

        expect(grouped.map(&:groups)).to eq([{"region" => nil}])
      end

      it "counts the buckets written before a key was added under nil, as they never recorded its value" do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: "{}")
        create_bucket(bucket: from_datetime + 15.minutes, units: "4.0", events_count: 1, grouped_by: {"region" => "eu"}.to_json)

        grouped = fetch.usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "")

        expect(grouped.map { [it.groups, it.value, it.events_count] }).to match_array(
          [
            [{"region" => nil}, BigDecimal("10.0"), 2],
            [{"region" => "eu"}, BigDecimal("4.0"), 1]
          ]
        )
      end

      it "drops a key the charge no longer groups on, combining the rows it split" do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: {"region" => "eu", "country" => "fr"}.to_json)
        create_bucket(bucket: from_datetime, units: "4.0", events_count: 1, grouped_by: {"region" => "eu", "country" => "de"}.to_json)
        create_bucket(bucket: from_datetime + 15.minutes, units: "1.0", events_count: 1, grouped_by: {"region" => "eu"}.to_json)

        grouped = fetch.usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "")

        expect(grouped.map { [it.groups, it.value, it.events_count] }).to eq([[{"region" => "eu"}, BigDecimal("15.0"), 4]])
      end

      it "groups a charge filter's buckets on the filter's keys, and the default bucket on the charge's" do
        charge_filter = create(:charge_filter, charge:, properties: {amount: "1", pricing_group_keys: ["country"]})
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, charge_filter_id: charge_filter.id, grouped_by: {"region" => "eu", "country" => "fr"}.to_json)
        create_bucket(bucket: from_datetime, units: "3.0", events_count: 1, grouped_by: {"region" => "us", "country" => "fr"}.to_json)

        usage_buckets = fetch.usage_buckets

        expect(usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: charge_filter.id).map { [it.groups, it.value] })
          .to eq([[{"country" => "fr"}, BigDecimal("10.0")]])
        expect(usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "").map { [it.groups, it.value] })
          .to eq([[{"region" => "us"}, BigDecimal("3.0")]])
      end

      it "keeps no group for a charge filter without keys of its own" do
        charge_filter = create(:charge_filter, charge:, properties: {amount: "1"})
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, charge_filter_id: charge_filter.id, grouped_by: {"region" => "eu"}.to_json)

        usage_buckets = fetch.usage_buckets

        expect(usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: charge_filter.id)).to eq([])
        expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: charge_filter.id).value).to eq(BigDecimal("10.0"))
      end

      context "when the charge groups on no key" do
        let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "1"}, created_at: 3.months.ago) }

        it "keeps no group, and the total across them" do
          create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: {"region" => "eu"}.to_json)
          create_bucket(bucket: from_datetime, units: "4.0", events_count: 1, grouped_by: {"region" => "us"}.to_json)

          usage_buckets = fetch.usage_buckets

          expect(usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "")).to eq([])
          expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "").value).to eq(BigDecimal("14.0"))
        end
      end

      context "when the charge accepts a target wallet and groups on no other key", :premium do
        let(:organization) do
          create(
            :organization,
            :serving_realtime_usage,
            clickhouse_events_store: true,
            feature_flags: ["realtime_usage"],
            premium_integrations: ["events_targeting_wallets"]
          )
        end
        let(:charge) { create(:standard_charge, plan:, billable_metric:, accepts_target_wallet: true, properties: {amount: "1"}, created_at: 3.months.ago) }

        it "groups on the wallet code, the buckets without one under nil" do
          create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: {"target_wallet_code" => "W"}.to_json)
          create_bucket(bucket: from_datetime, units: "4.0", events_count: 1, grouped_by: {"target_wallet_code" => ""}.to_json)
          create_bucket(bucket: from_datetime + 15.minutes, units: "1.0", events_count: 1, grouped_by: "{}")

          grouped = fetch.usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "")

          expect(grouped.map { [it.groups, it.value, it.events_count] }).to match_array(
            [
              [{"target_wallet_code" => "W"}, BigDecimal("10.0"), 2],
              [{"target_wallet_code" => nil}, BigDecimal("5.0"), 2]
            ]
          )
        end
      end
    end

    context "with a dynamic charge" do
      let(:charge) { create(:dynamic_charge, plan:, billable_metric:, properties: {pricing_group_keys: ["region"]}, created_at: 3.months.ago) }

      it "sums the precise amounts of the window, per charge and per group" do
        create_bucket(bucket: from_datetime, precise_total_amount_cents: "1000.000000000000001", grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime + 15.minutes, precise_total_amount_cents: "250.5", grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime, precise_total_amount_cents: "10", grouped_by: {"region" => "us"}.to_json)
        create_bucket(bucket: to_datetime + 15.minutes, precise_total_amount_cents: "99999", grouped_by: {"region" => "us"}.to_json)

        usage_buckets = fetch.usage_buckets

        expect(usage_buckets.precise_total_amount_cents_for(charge_id: charge.id, charge_filter_id: ""))
          .to eq(BigDecimal("1260.500000000000001"))
        expect(usage_buckets.grouped_precise_total_amount_cents_for(charge_id: charge.id, charge_filter_id: "")).to match_array(
          [
            {groups: {"region" => "eu"}, value: BigDecimal("1250.500000000000001")},
            {groups: {"region" => "us"}, value: BigDecimal(10)}
          ]
        )
      end
    end

    context "with a max metric" do
      let(:billable_metric) { create(:max_billable_metric, organization:) }

      it "keeps the largest bucket rather than adding them up, and counts every event" do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2)
        create_bucket(bucket: from_datetime + 15.minutes, units: "4.0", events_count: 1)

        totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

        expect([totals.value, totals.events_count]).to eq([BigDecimal("10.0"), 3])
      end

      it "takes the max across the groups as the charge total, and per group below it" do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime + 15.minutes, units: "4.0", events_count: 1, grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime, units: "12.0", events_count: 1, grouped_by: {"region" => "us"}.to_json)

        usage_buckets = fetch.usage_buckets

        expect(usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "").map { [it.groups, it.value] })
          .to match_array([[{"region" => "eu"}, BigDecimal("10.0")], [{"region" => "us"}, BigDecimal("12.0")]])
        expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "").value).to eq(BigDecimal("12.0"))
      end
    end

    context "with a latest metric" do
      let(:billable_metric) { create(:latest_billable_metric, organization:) }

      it "keeps the units of the most recent bucket, whatever their order" do
        create_bucket(bucket: from_datetime + 15.minutes, units: "4.0", events_count: 1)
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2)

        totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

        expect([totals.value, totals.events_count]).to eq([BigDecimal("4.0"), 3])
      end

      # Two groups can close on the same bucket, so the fold across them orders on the event time
      # the events store orders on, not on the bucket wall they share.
      it "picks the group holding the last event when two of them close on the same bucket" do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: {"region" => "eu"}.to_json, last_event_at: from_datetime + 10.minutes)
        create_bucket(bucket: from_datetime, units: "4.0", events_count: 1, grouped_by: {"region" => "us"}.to_json, last_event_at: from_datetime + 12.minutes)

        totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

        expect([totals.value, totals.events_count]).to eq([BigDecimal("4.0"), 3])
      end

      it "takes the latest across the groups as the charge total, and per group below it" do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2, grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime + 30.minutes, units: "4.0", events_count: 1, grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: from_datetime + 15.minutes, units: "12.0", events_count: 1, grouped_by: {"region" => "us"}.to_json)

        usage_buckets = fetch.usage_buckets

        expect(usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "").map { [it.groups, it.value] })
          .to match_array([[{"region" => "eu"}, BigDecimal("4.0")], [{"region" => "us"}, BigDecimal("12.0")]])
        expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "").value).to eq(BigDecimal("4.0"))
      end
    end

    context "with a plan mixing aggregation types" do
      let(:max_metric) { create(:max_billable_metric, organization:) }
      let(:max_charge) { create(:standard_charge, plan:, billable_metric: max_metric, created_at: 3.months.ago) }
      let(:latest_metric) { create(:latest_billable_metric, organization:) }
      let(:latest_charge) { create(:standard_charge, plan:, billable_metric: latest_metric, created_at: 3.months.ago) }
      let(:charges) { [charge, max_charge, latest_charge] }

      before do
        create_bucket(bucket: from_datetime, units: "10.0", events_count: 2)
        create_bucket(bucket: from_datetime + 15.minutes, units: "4.0", events_count: 1)

        [[max_metric, max_charge], [latest_metric, latest_charge]].each do |metric, billed_charge|
          [[from_datetime, "10.0"], [from_datetime + 15.minutes, "4.0"]].each do |bucket, units|
            create(
              :clickhouse_usage_bucket,
              organization:, customer:, subscription:, charge: billed_charge, billable_metric: metric,
              bucket:, units:, events_count: 1,
              aggregation_type: stream_aggregation_type(metric), last_event_at: bucket
            )
          end
        end
      end

      it "answers each charge by its own type, out of a single read" do
        queries = capture_queries { fetch }
        usage_buckets = fetch.usage_buckets

        expect(queries.count { |sql| sql.include?("usage_buckets_15m") }).to eq(1)
        expect(usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "").value).to eq(BigDecimal("14.0"))
        expect(usage_buckets.aggregation_result_for(charge_id: max_charge.id, charge_filter_id: "").value).to eq(BigDecimal("10.0"))
        expect(usage_buckets.aggregation_result_for(charge_id: latest_charge.id, charge_filter_id: "").value).to eq(BigDecimal("4.0"))
      end
    end

    context "when the window holds no bucket" do
      it "returns an empty set rather than raising" do
        create_bucket(bucket: from_datetime - 1.day)

        expect(fetch.usage_buckets).to be_empty
      end
    end

    context "when the plan carries no servable charge" do
      let(:charges) { [] }

      it "reads nothing" do
        create_bucket(bucket: from_datetime)

        queries = capture_queries { fetch }

        expect(queries.count { |sql| sql.include?("usage_buckets_15m") }).to eq(0)
        expect(fetch.usage_buckets).to be_nil
      end
    end

    context "when clickhouse is unreachable" do
      before do
        allow(Clickhouse::UsageBucket).to receive(:where).and_raise(ActiveRecord::ConnectionNotEstablished)
        allow(Sentry).to receive(:capture_exception)
      end

      it "fails, so the caller knows the buckets were not read rather than empty" do
        expect(fetch).to be_failure
        expect(fetch.error).to be_a(BaseService::ServiceFailure)
        expect(fetch.error.code).to eq("usage_buckets_read_failure")
        expect(fetch.usage_buckets).to be_nil
      end
    end

    # The driver signals a broken connection with any of these, and none of them is an
    # ActiveRecordError, so each one used to reach the caller as a 500.
    [Errno::ECONNRESET, NoMethodError, Net::ReadTimeout, JSON::ParserError].each do |error_class|
      context "when the read raises #{error_class}" do
        before do
          allow(Clickhouse::UsageBucket).to receive(:where).and_raise(error_class)
          allow(Sentry).to receive(:capture_exception)
        end

        it "fails rather than raising" do
          expect(fetch).to be_failure
          expect(fetch.error.code).to eq("usage_buckets_read_failure")
        end

        it "reports it, as a silent fallback would hide an unreachable clickhouse" do
          fetch

          expect(Sentry).to have_received(:capture_exception).with(an_instance_of(error_class))
        end
      end
    end

    context "when the read succeeds" do
      before do
        allow(Events::Stores::Utils::ClickhouseConnection).to receive(:with_retry).and_call_original
        create_bucket(bucket: from_datetime)
      end

      it "goes through the shared retry helper, like every other clickhouse read" do
        expect(fetch.usage_buckets).not_to be_nil
        expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:with_retry)
      end
    end
  end

  describe "the emitted query" do
    let(:other_charge) { create(:standard_charge, plan:, billable_metric:, created_at: 3.months.ago) }
    let(:charges) { [charge, other_charge] }

    it "seeks the sort order prefix and states the delete marker" do
      create_bucket(bucket: from_datetime)

      queries = capture_queries { fetch }
      sql = queries.find { |query| query.include?("sum(units)") }.delete('"')

      expect(sql).to include("organization_id", "subscription_id", "charge_id IN", "FINAL", "is_deleted")
    end

    it "leaves out the charges the computation is not about" do
      create_bucket(bucket: from_datetime, units: "10.0")
      create_bucket(bucket: from_datetime, units: "7.0", billed_charge: other_charge)

      queries = capture_queries { described_class.call(subscription:, boundaries:, charges: [charge]) }
      sql = queries.find { |query| query.include?("sum(units)") }

      expect(sql).to include(charge.id)
      expect(sql).not_to include(other_charge.id)
    end
  end

  describe "the served window" do
    context "when the window starts inside a bucket" do
      let(:from_datetime) { Time.current.beginning_of_day - 1.day + 1.second }

      it "floors the start, so the enclosing bucket is counted" do
        create_bucket(bucket: from_datetime - 1.second, units: "7.0", events_count: 1)

        totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

        expect(totals.value).to eq(BigDecimal("7.0"))
      end
    end

    # A customer timezone change opens the period at the previous `charges_to_datetime` plus one
    # second (`Subscriptions::DatesService#charges_from_datetime`), so the start lands a whole
    # second past a bucket wall. Flooring counts that bucket: the second it adds is the hole the
    # correction leaves between the two periods, which no invoice bills.
    context "when the window starts one second after the previous period" do
      let(:bucket_wall) { Time.current.beginning_of_day - 1.day }
      let(:previous_charges_to_datetime) { (bucket_wall - 1.second).end_of_day }
      let(:from_datetime) { previous_charges_to_datetime + 1.second }

      it "floors the start, counting the bucket that holds the second before the period" do
        create_bucket(bucket: bucket_wall, units: "7.0", events_count: 1)

        totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

        expect(totals.value).to eq(BigDecimal("7.0"))
      end
    end

    context "when the window ends inside a bucket" do
      let(:to_datetime) { from_datetime + 1.month - 1.second }

      it "tops the end, so the enclosing bucket is counted" do
        create_bucket(bucket: from_datetime + 1.month - 15.minutes, units: "3.0", events_count: 1)

        totals = fetch.usage_buckets.aggregation_result_for(charge_id: charge.id, charge_filter_id: "")

        expect(totals.value).to eq(BigDecimal("3.0"))
      end
    end

    context "when the window ends on a bucket wall" do
      it "leaves out the bucket opening at the end" do
        create_bucket(bucket: to_datetime, units: "3.0", events_count: 1)

        expect(fetch.usage_buckets).to be_empty
      end
    end
  end

  describe "the window the buckets miss" do
    # The pipeline learned of the subscription at 00:20, so its buckets are complete from 00:45:
    # 00:20 plus the 15 min margin, ceiled to the next wall.
    let(:subscription) do
      create(:subscription, organization:, customer:, plan:, started_at: from_datetime, created_at: from_datetime,
        start_recorded_at: from_datetime + 20.minutes)
    end
    let(:complete_from) { from_datetime + 45.minutes }

    def create_event(timestamp:, value: "21.0", metric: billable_metric, properties: {}, **attributes)
      create(
        :clickhouse_events_enriched,
        organization:, customer:, subscription:, billable_metric: metric,
        timestamp:, value:, decimal_value: BigDecimal(value), properties:, **attributes
      )
    end

    def totals(target_charge = charge, charge_filter_id: "")
      fetch.usage_buckets.aggregation_result_for(charge_id: target_charge.id, charge_filter_id:)
    end

    it "reads the events up to the wall and the buckets from it" do
      create_bucket(bucket: from_datetime, units: "99.0", events_count: 9)
      create_event(timestamp: from_datetime + 5.minutes, value: "5.0")
      create_event(timestamp: complete_from - 1.second, value: "7.0")
      create_event(timestamp: complete_from, value: "1000.0")
      create_bucket(bucket: complete_from, units: "10.0", events_count: 2)

      expect(totals.value).to eq(BigDecimal("22.0")) # 5 + 7 from the events, 10 from the buckets
      expect(totals.events_count).to eq(4)
    end

    it "reports the read" do
      allow(Yabeda.realtime_usage.raw_window_read_duration).to receive(:measure)
      create_bucket(bucket: complete_from)

      fetch

      expect(Yabeda.realtime_usage.raw_window_read_duration).to have_received(:measure).with({part: "head"}, kind_of(Numeric))
    end

    context "with a count metric" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }

      it "adds the events counted before the wall" do
        create_event(timestamp: from_datetime + 5.minutes)
        create_event(timestamp: from_datetime + 10.minutes)
        create_bucket(bucket: complete_from, units: "3.0", events_count: 3)

        expect(totals.value).to eq(BigDecimal("5.0")) # 2 events + 3 in the buckets
        expect(totals.events_count).to eq(5)
      end
    end

    context "with a max metric" do
      let(:billable_metric) { create(:max_billable_metric, organization:) }

      it "keeps the larger of the two sides" do
        create_event(timestamp: from_datetime + 5.minutes, value: "50.0")
        create_bucket(bucket: complete_from, units: "30.0", events_count: 1)

        expect(totals.value).to eq(BigDecimal("50.0"))
        expect(totals.events_count).to eq(2)
      end
    end

    context "with a latest metric" do
      let(:billable_metric) { create(:latest_billable_metric, organization:) }

      it "keeps the value of the later event" do
        create_event(timestamp: from_datetime + 5.minutes, value: "8.0")
        create_bucket(bucket: complete_from, units: "3.0", events_count: 1)

        expect(totals.value).to eq(BigDecimal("3.0"))
      end

      context "when only the events hold the charge" do
        let(:other_charge) { create(:standard_charge, plan:, billable_metric: create(:sum_billable_metric, organization:), created_at: 3.months.ago) }
        let(:charges) { [charge, other_charge] }

        it "takes the value of the events" do
          create_event(timestamp: from_datetime + 5.minutes, value: "8.0")
          create_bucket(bucket: complete_from, billed_charge: other_charge, billable_metric: other_charge.billable_metric)

          expect(totals.value).to eq(BigDecimal("8.0"))
        end
      end
    end

    it "groups the events as the buckets, an absent value under nil" do
      create_event(timestamp: from_datetime + 5.minutes, value: "5.0", properties: {"region" => "eu"})
      create_event(timestamp: from_datetime + 6.minutes, value: "2.0")
      create_bucket(bucket: complete_from, units: "10.0", events_count: 1, grouped_by: {"region" => "eu"}.to_json)
      create_bucket(bucket: complete_from, units: "1.0", events_count: 1, grouped_by: {"region" => "us"}.to_json)

      grouped = fetch.usage_buckets.grouped_aggregation_results_for(charge_id: charge.id, charge_filter_id: "")

      expect(grouped.map { [it.groups, it.value] }).to match_array(
        [
          [{"region" => "eu"}, BigDecimal("15.0")],
          [{"region" => "us"}, BigDecimal("1.0")],
          [{"region" => nil}, BigDecimal("2.0")]
        ]
      )
    end

    context "with a charge filter" do
      let(:charge_filter) { create(:charge_filter, charge:) }

      before do
        create(:charge_filter_value, charge_filter:, values: ["eu"],
          billable_metric_filter: create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]))
      end

      it "attributes the events to the filter they match, the others to the default bucket" do
        create_event(timestamp: from_datetime + 5.minutes, value: "5.0", properties: {"region" => "eu"})
        create_event(timestamp: from_datetime + 6.minutes, value: "2.0", properties: {"region" => "us"})
        create_bucket(bucket: complete_from, units: "10.0", events_count: 1, charge_filter_id: charge_filter.id)

        expect(totals(charge_filter_id: charge_filter.id).value).to eq(BigDecimal("15.0"))
        expect(totals.value).to eq(BigDecimal("2.0"))
      end
    end

    context "with a recurring metric" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

      it "adds the events before the wall to the window" do
        create_event(timestamp: from_datetime + 5.minutes, value: "5.0")
        create_bucket(bucket: complete_from, units: "10.0", events_count: 1)

        expect(totals.value).to eq(BigDecimal("15.0"))
      end
    end

    context "with a dynamic charge" do
      let(:charge) { create(:dynamic_charge, plan:, billable_metric:, created_at: 3.months.ago) }

      it "adds the precise amounts of the events" do
        create_event(timestamp: from_datetime + 5.minutes, precise_total_amount_cents: "120.5")
        create_bucket(bucket: complete_from, precise_total_amount_cents: "10.0")

        expect(fetch.usage_buckets.precise_total_amount_cents_for(charge_id: charge.id, charge_filter_id: ""))
          .to eq(BigDecimal("130.5"))
      end
    end

    context "when the plan was overridden during the window" do
      # The override copied the charges at 00:20, so the wall stays at 00:45 for a subscription started long before.
      let(:subscription) do
        create(:subscription, organization:, customer:, plan:, started_at: 3.months.ago, start_recorded_at: 3.months.ago)
      end
      let(:parent_plan) { create(:plan, organization:) }
      let(:parent_charge) { create(:standard_charge, plan: parent_plan, billable_metric:, created_at: 3.months.ago) }
      let(:plan) { create(:plan, organization:, parent: parent_plan) }
      let(:charge) { create(:standard_charge, plan:, billable_metric:, parent: parent_charge, created_at: from_datetime + 20.minutes) }

      it "reads the usage before the switch from the events, whatever charge the buckets keep it under" do
        create_bucket(bucket: from_datetime, billed_charge: parent_charge, units: "5.0")
        create_event(timestamp: from_datetime + 5.minutes, value: "5.0")
        create_bucket(bucket: complete_from, units: "10.0", events_count: 1)

        expect(totals.value).to eq(BigDecimal("15.0"))
      end
    end

    context "when a charge was added during the window" do
      # The pipeline learned of the subscription long ago, but of the added charge at 00:20.
      let(:subscription) do
        create(:subscription, organization:, customer:, plan:, started_at: 3.months.ago, start_recorded_at: 3.months.ago)
      end
      let(:added_metric) { create(:sum_billable_metric, organization:) }
      let(:added_charge) { create(:standard_charge, plan:, billable_metric: added_metric, created_at: from_datetime + 20.minutes) }
      let(:charges) { [charge, added_charge] }

      it "reads every charge from the events up to the wall the added charge sets" do
        create_bucket(bucket: from_datetime, units: "99.0")
        create_event(timestamp: from_datetime + 5.minutes, value: "5.0")
        create_event(timestamp: from_datetime + 10.minutes, value: "3.0", metric: added_metric)
        create_bucket(bucket: complete_from, units: "10.0", events_count: 1)
        create_bucket(bucket: complete_from, units: "2.0", events_count: 1, billed_charge: added_charge, billable_metric: added_metric)

        expect(totals.value).to eq(BigDecimal("15.0")) # 5 from the events, 10 from the buckets, the 99 before the wall left out
        expect(totals(added_charge).value).to eq(BigDecimal("5.0")) # 3 from the events, 2 from the buckets
      end
    end

    context "when the buckets hold nothing from the wall" do
      it "returns no set, so every charge reads its events, a recurring one included" do
        create_event(timestamp: from_datetime + 5.minutes)

        expect(fetch).to be_success
        expect(fetch.usage_buckets).to be_nil
      end
    end

    context "when the plan holds more filters than the scans allow" do
      before { stub_const("RealtimeUsage::RawWindowsScan::MAX_SCANS", 0) }

      it "returns no set, so every charge reads its events" do
        create_bucket(bucket: complete_from)
        create_event(timestamp: from_datetime + 5.minutes)

        expect(fetch.usage_buckets).to be_nil
      end
    end

    context "when the wall comes after the window" do
      let(:subscription) do
        create(:subscription, organization:, customer:, plan:, started_at: from_datetime, start_recorded_at: to_datetime)
      end

      it "reads the whole window from the events" do
        create_bucket(bucket: from_datetime, units: "99.0")
        create_event(timestamp: from_datetime + 5.minutes, value: "5.0")
        create_event(timestamp: to_datetime, value: "2.0")

        expect(totals.value).to eq(BigDecimal("7.0"))
      end

      it "reports the read" do
        allow(Yabeda.realtime_usage.raw_window_read_duration).to receive(:measure)

        fetch

        expect(Yabeda.realtime_usage.raw_window_read_duration).to have_received(:measure).with({part: "whole"}, kind_of(Numeric))
      end

      context "when the events read fails" do
        before do
          allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry)
            .and_raise(ActiveRecord::ConnectionNotEstablished)
          allow(Sentry).to receive(:capture_exception)
        end

        it "fails rather than raising" do
          expect(fetch).to be_failure
          expect(fetch.error.code).to eq("usage_buckets_read_failure")
          expect(Sentry).to have_received(:capture_exception).with(an_instance_of(ActiveRecord::ConnectionNotEstablished))
        end
      end
    end

    context "when the wall comes before the window" do
      let(:subscription) do
        create(:subscription, organization:, customer:, plan:, started_at: from_datetime - 1.month,
          start_recorded_at: from_datetime - 1.month)
      end

      it "reads only the buckets" do
        create_bucket(bucket: from_datetime, units: "10.0")
        create_event(timestamp: from_datetime + 5.minutes, value: "5.0")

        queries = capture_queries { expect(totals.value).to eq(BigDecimal("10.0")) }

        expect(queries.grep(/events_enriched/)).to be_empty
      end

      context "when the plan holds more filters than the scans allow" do
        before { stub_const("RealtimeUsage::RawWindowsScan::MAX_SCANS", 0) }

        it "still serves the buckets, as nothing is read from the events" do
          create_bucket(bucket: from_datetime, units: "10.0")

          expect(totals.value).to eq(BigDecimal("10.0"))
        end
      end
    end

    context "when the subscription started before the change was recorded" do
      # created_at and started_at plus one hour plus the margin, ceiled: 01:15.
      let(:subscription) do
        create(:subscription, organization:, customer:, plan:, started_at: from_datetime, created_at: from_datetime,
          start_recorded_at: nil)
      end

      it "reads the events up to the wall derived from its creation" do
        create_bucket(bucket: from_datetime + 1.hour, units: "99.0")
        create_event(timestamp: from_datetime + 70.minutes, value: "5.0")
        create_bucket(bucket: from_datetime + 75.minutes, units: "10.0")

        expect(totals.value).to eq(BigDecimal("15.0"))
      end
    end

    context "when the subscription was terminated inside a bucket" do
      let(:terminated_at) { from_datetime + 2.days + 5.minutes }
      let(:subscription) do
        create(:subscription, :terminated, organization:, customer:, plan:, started_at: from_datetime - 1.month,
          start_recorded_at: from_datetime - 1.month, terminated_at:)
      end

      it "reads that bucket from the events, up to the termination" do
        create_bucket(bucket: from_datetime, units: "10.0")
        create_bucket(bucket: from_datetime + 2.days, units: "99.0") # holds the successor's events
        create_event(timestamp: terminated_at - 2.minutes, value: "5.0")
        create_event(timestamp: terminated_at + 2.minutes, value: "1000.0")

        expect(totals.value).to eq(BigDecimal("15.0"))
      end

      it "reports the read" do
        allow(Yabeda.realtime_usage.raw_window_read_duration).to receive(:measure)
        create_bucket(bucket: from_datetime)

        fetch

        expect(Yabeda.realtime_usage.raw_window_read_duration).to have_received(:measure).with({part: "tail"}, kind_of(Numeric))
      end
    end

    context "when the subscription was terminated on a bucket wall" do
      # Its billing period ends at the termination, as the dates service bounds it.
      let(:terminated_at) { from_datetime + 2.days }
      let(:to_datetime) { terminated_at }
      let(:subscription) do
        create(:subscription, :terminated, organization:, customer:, plan:, started_at: from_datetime - 1.month,
          start_recorded_at: from_datetime - 1.month, terminated_at:)
      end

      it "reads only the buckets before it" do
        create_bucket(bucket: from_datetime, units: "10.0")
        create_bucket(bucket: terminated_at, units: "99.0") # holds the successor's events
        create_event(timestamp: terminated_at - 2.minutes, value: "5.0")

        queries = capture_queries { expect(totals.value).to eq(BigDecimal("10.0")) }

        expect(queries.grep(/events_enriched/)).to be_empty
      end
    end

    context "when the subscription was terminated after the window" do
      let(:terminated_at) { to_datetime + 5.minutes }
      let(:subscription) do
        create(:subscription, :terminated, organization:, customer:, plan:, started_at: from_datetime - 1.month,
          start_recorded_at: from_datetime - 1.month, terminated_at:)
      end

      it "reads only the buckets of the window" do
        create_bucket(bucket: to_datetime - 15.minutes, units: "10.0")
        create_bucket(bucket: to_datetime, units: "99.0")

        queries = capture_queries { expect(totals.value).to eq(BigDecimal("10.0")) }

        expect(queries.grep(/events_enriched/)).to be_empty
      end
    end

    context "when the subscription also started inside the window" do
      let(:terminated_at) { from_datetime + 2.days + 5.minutes }
      let(:subscription) do
        create(:subscription, :terminated, organization:, customer:, plan:, started_at: from_datetime,
          created_at: from_datetime, start_recorded_at: from_datetime + 20.minutes, terminated_at:)
      end

      it "reads both ends from the events and the buckets between them" do
        allow(Yabeda.realtime_usage.raw_window_read_duration).to receive(:measure)
        create_event(timestamp: from_datetime + 5.minutes, value: "5.0")
        create_bucket(bucket: complete_from, units: "10.0")
        create_event(timestamp: terminated_at - 2.minutes, value: "1.0")

        expect(totals.value).to eq(BigDecimal("16.0"))
        expect(Yabeda.realtime_usage.raw_window_read_duration)
          .to have_received(:measure).with({part: "head_and_tail"}, kind_of(Numeric))
      end
    end
  end

  describe "the gate" do
    before { create_bucket(bucket: from_datetime) }

    context "when the organization flag is off" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it { expect(fetch).to be_success }
      it { expect(fetch.usage_buckets).to be_nil }
    end

    context "when the organization still reads the postgres events store" do
      let(:organization) { create(:organization, :serving_realtime_usage, feature_flags: ["realtime_usage"]) }

      it { expect(fetch).to be_success }
      it { expect(fetch.usage_buckets).to be_nil }
    end

    context "when the kill switch is off" do
      let(:realtime_usage_enabled) { nil }

      it { expect(fetch).to be_success }
      it { expect(fetch.usage_buckets).to be_nil }
    end
  end
end
