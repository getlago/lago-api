# frozen_string_literal: true

require "rails_helper"

RSpec.describe Events::Stores::Provider do
  subject(:provider) { described_class.new(organization:, billing_context:) }

  let(:organization) { create(:organization) }
  let(:subscription) { create(:subscription, organization:) }
  let(:billing_context) { Billing::Context.from(subscription:) }
  let(:boundaries) { {from_datetime: Time.current.beginning_of_month, to_datetime: Time.current} }

  let(:charges_from_datetime) { boundaries[:from_datetime] }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:) }
  let(:metered_item) do
    Fees::ChargeService::MeteredItem.from_charge(
      charge:,
      boundaries: BillingPeriodBoundaries.new(
        from_datetime: boundaries[:from_datetime],
        to_datetime: boundaries[:to_datetime],
        charges_from_datetime:,
        charges_to_datetime: boundaries[:to_datetime],
        charges_duration: nil,
        timestamp: nil
      )
    )
  end

  describe "#store_for" do
    it "returns a store configured for the metered item and the given window" do
      store = provider.store_for(metered_item:, boundaries:)

      expect(store).to be_a(Events::Stores::PostgresStore)
      expect(store.code).to eq(billable_metric.code)
      expect(store.billing_context).to eq(billing_context)
      expect(store.boundaries).to eq(boundaries)
    end

    it "forwards the filters" do
      charge_filter = create(:charge_filter, charge:)
      filters = {charge_id: charge.id, charge_filter:, matching_filters: {"key" => ["value"]}, ignored_filters: []}

      store = provider.store_for(metered_item:, boundaries:, filters:)

      expect(store.filters).to eq(filters)
      expect(store.matching_filters).to eq({"key" => ["value"]})
    end

    it "takes the window per call, so one provider serves aggregations on different windows" do
      other_boundaries = boundaries.merge(max_timestamp: boundaries[:from_datetime] + 1.day)

      expect(provider.store_for(metered_item:, boundaries:).boundaries).to eq(boundaries)
      expect(provider.store_for(metered_item:, boundaries: other_boundaries).boundaries).to eq(other_boundaries)
    end

    it "mints one instance per call, so aggregators cannot share per-charge state" do
      first = provider.store_for(metered_item:, boundaries:)
      second = provider.store_for(metered_item:, boundaries:)

      expect(first).not_to be(second)

      first.aggregation_property = "total_count"
      expect(second.aggregation_property).to be_nil
    end
  end

  describe "#may_precompute?" do
    subject(:provider) do
      described_class.new(organization:, billing_context:, boundaries: metered_item.boundaries, serve_current_usage_from_buckets: true)
    end

    include_context "with realtime usage availability"

    let(:organization) do
      create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage"])
    end

    before { allow(RealtimeUsage::FetchBucketsService).to receive(:call) }

    it "is true when every gate that does not depend on a charge holds, without reading clickhouse" do
      expect(provider.may_precompute?).to be(true)
      expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
    end

    context "when the provider was not asked to serve the buckets" do
      subject(:provider) { described_class.new(organization:, billing_context:, boundaries: metered_item.boundaries) }

      it "is false" do
        expect(provider.may_precompute?).to be(false)
      end
    end

    context "when the read is restricted to some pricing group values" do
      subject(:provider) do
        described_class.new(
          organization:,
          billing_context:,
          boundaries: metered_item.boundaries,
          serve_current_usage_from_buckets: true,
          usage_filters: UsageFilters.new(filter_by_group: {"region" => "us"})
        )
      end

      it "is false" do
        expect(provider.may_precompute?).to be(false)
      end
    end

    context "when the read covers the whole lifetime of the subscription" do
      subject(:provider) do
        described_class.new(
          organization:,
          billing_context:,
          boundaries: metered_item.boundaries,
          serve_current_usage_from_buckets: true,
          usage_filters: UsageFilters.new(full_usage: true)
        )
      end

      it "is false" do
        expect(provider.may_precompute?).to be(false)
      end
    end

    # The caller skips per-charge work on the strength of this answer, so an organization the
    # feature is off for has to be refused here rather than one store at a time.
    context "when realtime usage is disabled for the organization" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it "is false" do
        expect(provider.may_precompute?).to be(false)
      end
    end

    context "when the window opens before the organization is served from the buckets" do
      before { organization.update!(realtime_usage_serving_starts_at: boundaries[:from_datetime] + 1.second) }

      it "is false, as the buckets may miss the start of the window" do
        expect(provider.may_precompute?).to be(false)
      end
    end

    context "when the window opens as the organization starts being served from the buckets" do
      before { organization.update!(realtime_usage_serving_starts_at: boundaries[:from_datetime]) }

      it "is true" do
        expect(provider.may_precompute?).to be(true)
      end
    end

    # A yearly plan billing its charges monthly opens its charges window months after its period.
    context "when the charges window opens after the period" do
      let(:boundaries) { {from_datetime: Time.current.beginning_of_month - 3.months, to_datetime: Time.current} }
      let(:charges_from_datetime) { Time.current.beginning_of_month }

      before { organization.update!(realtime_usage_serving_starts_at: Time.current.beginning_of_month - 1.month) }

      it "reads the charges window" do
        expect(provider.may_precompute?).to be(true)
      end
    end

    context "without a window" do
      subject(:provider) do
        described_class.new(organization:, billing_context:, serve_current_usage_from_buckets: true)
      end

      it "is false" do
        expect(provider.may_precompute?).to be(false)
      end
    end

    context "when realtime usage is enabled for the organization" do
      let(:organization) do
        create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage"])
      end

      it "is true" do
        expect(provider.may_precompute?).to be(true)
      end
    end

    # The buckets are built from events_enriched, which the product events pipeline does not
    # write to.
    context "when the organization is on the product events pipeline" do
      let(:organization) do
        create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: %w[realtime_usage product_catalog])
      end

      before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw" }
      after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

      it "is false" do
        expect(provider.may_precompute?).to be(false)
      end
    end
  end

  describe "#store_for, with the usage buckets" do
    subject(:provider) do
      described_class.new(
        organization:,
        billing_context:,
        serve_current_usage_from_buckets: true,
        boundaries: billing_boundaries,
        charges: [charge]
      )
    end

    include_context "with realtime usage availability"

    let(:organization) do
      create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage"])
    end
    let(:billable_metric) { create(:sum_billable_metric, organization:) }
    let(:billing_boundaries) { metered_item.boundaries }
    let(:totals) { Events::Stores::UsageBucketSet::Totals.new(aggregation_type: "sum", units: BigDecimal("42.5"), events_count: 7, last_event_at: Time.current) }
    let(:bucket_set) { Events::Stores::UsageBucketSet.new(totals: {[charge.id, ""] => totals}) }
    let(:store) { provider.store_for(metered_item:, boundaries:, filters:) }
    let(:filters) { {} }

    before do
      allow(RealtimeUsage::FetchBucketsService).to receive(:call)
        .and_return(RealtimeUsage::FetchBucketsService::Result.new.tap { it.usage_buckets = bucket_set })
    end

    it "wraps the store in the bucket-backed one" do
      expect(store).to be_a(Events::Stores::UsageBucketStore)
      expect(store.sum.value).to eq(BigDecimal("42.5"))
      expect(store.__getobj__).to be_a(Events::Stores::ClickhouseStore)
    end

    it "reads the buckets once, however many charges it is asked about" do
      provider.store_for(metered_item:, boundaries:)
      provider.store_for(metered_item:, boundaries:)

      expect(RealtimeUsage::FetchBucketsService).to have_received(:call).once
    end

    context "without the opt-in" do
      subject(:provider) do
        described_class.new(organization:, billing_context:, boundaries: billing_boundaries)
      end

      it "reads events, without asking clickhouse for buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
      end
    end

    context "when the organization is not enabled for realtime usage" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it "reads events, without asking clickhouse for buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
      end
    end

    context "when the organization still reads the postgres events store" do
      let(:organization) { create(:organization, :serving_realtime_usage, feature_flags: ["realtime_usage"]) }

      it "reads events, because the buckets and the postgres events would disagree" do
        expect(store).to be_a(Events::Stores::PostgresStore)
      end
    end

    context "when the deployment kill switch is off" do
      let(:realtime_usage_enabled) { nil }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with a count_agg charge" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }
      let(:totals) { Events::Stores::UsageBucketSet::Totals.new(aggregation_type: "count", units: BigDecimal(7), events_count: 7, last_event_at: Time.current) }

      it "serves the units, which the pipeline already counts one per event" do
        expect(store.count.value).to eq(7)
      end
    end

    context "with a prorated charge" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:, prorated: true) }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with a recurring metric" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

      it "reads events, because the units carry over from before this window" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end

      context "when recurring sums are served from the buckets" do
        let(:organization) do
          create(
            :organization,
            :serving_realtime_usage,
            clickhouse_events_store: true,
            feature_flags: %w[realtime_usage realtime_usage_recurring_sum]
          )
        end
        let(:period) do
          RecurringAggregationSnapshots::FetchService::Period.new(
            to_datetime: billing_boundaries.charges_from_datetime - 1.second,
            watermark: billing_boundaries.charges_from_datetime + 1.hour
          )
        end

        it "wraps the store in a bucket-backed one answering the delta from the window", clickhouse: true do
          expect(store).to be_a(Events::Stores::UsageBucketStore)
          expect(store.recurring_fallback_reason(period)).to be_nil
          expect(provider.recurring_refusal_reason(metered_item)).to be_nil
        end

        context "with filters" do
          let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
          let(:pricing_buckets) do
            Fees::ChargeService::Sources::Charge.new(charge: Charge.find(charge.id), boundaries: nil).pricing_buckets
          end

          before do
            %w[eu us].each do |value|
              create(:charge_filter_value, charge_filter: create(:charge_filter, charge:), billable_metric_filter: region, values: [value])
            end
          end

          # Without the scan of the charge's filters, which only reads their late events here
          it "reads the late events of every filter of the charge once", clickhouse: true do
            allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_call_original

            reasons = pricing_buckets.map do |item|
              filters = {
                charge_id: charge.id,
                charge_filter: item.charge_filter,
                matching_filters: item.matching_and_ignored_filters.matching_filters,
                ignored_filters: item.matching_and_ignored_filters.ignored_filters
              }

              provider.store_for(metered_item:, boundaries:, filters:).recurring_fallback_reason(period)
            end

            expect(reasons).to eq([nil, nil, nil])
            expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).once
          end
        end

        context "when the aggregator reads the sum without a snapshot" do
          before { allow(store.__getobj__).to receive(:sum).and_return(:events_sum) }

          it "reads it from the events, as the window alone is not the recurring total" do
            expect(store.sum).to eq(:events_sum)
          end
        end

        context "when the window holds no bucket at all" do
          let(:bucket_set) { Events::Stores::UsageBucketSet.new }

          it "serves it, as most recurring charges are polled without a new event" do
            expect(store).to be_a(Events::Stores::UsageBucketStore)
          end
        end

        context "when the prefetch refused the window" do
          before do
            allow(RealtimeUsage::FetchBucketsService).to receive(:call)
              .and_return(RealtimeUsage::FetchBucketsService::Result.new)
          end

          it "reads events, as nothing was fetched to serve from" do
            expect(store).to be_a(Events::Stores::ClickhouseStore)
          end
        end

        context "when the organization does not read the snapshots" do
          let(:organization) do
            create(:organization, :serving_realtime_usage, clickhouse_events_store: true,
              feature_flags: %w[realtime_usage realtime_usage_recurring_sum skip_recurring_aggregation_snapshots])
          end

          it "reads events, as the buckets have no snapshot to add the window to" do
            expect(store).to be_a(Events::Stores::ClickhouseStore)
            expect(provider.recurring_refusal_reason(metered_item)).to eq("no_snapshot_read")
          end
        end

        context "with a dynamic charge" do
          let(:charge) { create(:dynamic_charge, plan: subscription.plan, billable_metric:) }

          it "reads events, as its precise amounts span the whole history" do
            expect(store).to be_a(Events::Stores::ClickhouseStore)
            expect(provider.recurring_refusal_reason(metered_item)).to eq("dynamic")
          end
        end

        context "with the incremental charge cache" do
          subject(:provider) do
            described_class.new(
              organization:,
              billing_context:,
              serve_current_usage_from_buckets: true,
              boundaries: billing_boundaries,
              charges: [charge],
              incremental_charge_cache: true
            )
          end

          it "wraps the scan store, which a fallback to events reads through" do
            expect(store).to be_a(Events::Stores::UsageBucketStore)
            expect(store.__getobj__).to be_a(Events::Stores::ChargeFiltersScanStore)
          end
        end

        context "when the subscription is the upgrade of another" do
          let(:subscription) { create(:subscription, :with_previous_subscription, organization:) }

          it "reads events, as the snapshots hold usage bucketed under the previous subscription" do
            expect(store).to be_a(Events::Stores::ClickhouseStore)
            expect(provider.recurring_refusal_reason(metered_item)).to eq("has_predecessor")
          end
        end
      end
    end

    context "with an aggregation the buckets cannot reconstruct" do
      let(:billable_metric) { create(:weighted_sum_billable_metric, organization:) }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with a max metric" do
      let(:billable_metric) { create(:max_billable_metric, organization:) }
      let(:totals) do
        Events::Stores::UsageBucketSet::Totals.new(
          aggregation_type: "max", units: BigDecimal(12), events_count: 3, last_event_at: Time.current
        )
      end

      it "serves it from the buckets" do
        expect(store).to be_a(Events::Stores::UsageBucketStore)
        expect(store.max.value).to eq(BigDecimal(12))
      end
    end

    context "with a latest metric" do
      let(:billable_metric) { create(:latest_billable_metric, organization:) }
      let(:totals) do
        Events::Stores::UsageBucketSet::Totals.new(
          aggregation_type: "latest", units: BigDecimal(12), events_count: 3, last_event_at: Time.current
        )
      end

      it "serves it from the buckets" do
        expect(store).to be_a(Events::Stores::UsageBucketStore)
        expect(store.last.value).to eq(BigDecimal(12))
      end
    end

    context "with a unique_count metric" do
      let(:billable_metric) { create(:unique_count_billable_metric, organization:) }

      it "reads events, because distincts do not recompose across buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with an excluded charge model" do
      let(:charge) { create(:percentage_charge, plan: subscription.plan, billable_metric:) }

      it "reads events, without asking clickhouse for buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
      end
    end

    context "when the store is already scoped to one group" do
      let(:filters) { {grouped_by_values: {"region" => "us"}} }

      it "reads events, because the totals answer for the whole charge" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with a pay-in-advance event" do
      let(:filters) { {event: create(:event, organization_id: organization.id, subscription_id: subscription.id)} }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with no charge filter" do
      let(:filters) { {charge_filter: ChargeFilter.new(charge:)} }

      it "looks the charge up under the empty-string sentinel the pipeline writes" do
        expect(store.sum.value).to eq(BigDecimal("42.5"))
      end
    end

    context "with a persisted charge filter" do
      let(:charge_filter) { create(:charge_filter, charge:) }
      let(:bucket_set) { Events::Stores::UsageBucketSet.new(totals: {[charge.id, charge_filter.id] => totals}) }
      let(:filters) { {charge_filter:} }

      it "serves the row of that filter" do
        expect(store.sum.value).to eq(BigDecimal("42.5"))
      end

      it "answers zero for the unfiltered charge" do
        expect(provider.store_for(metered_item:, boundaries:).sum.value).to eq(0)
      end
    end

    context "when the window holds no bucket at all" do
      let(:bucket_set) { Events::Stores::UsageBucketSet.new }

      it "reads events, as an empty set is no proof the pipeline wrote this window" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "when the window holds buckets for another charge only" do
      let(:bucket_set) { Events::Stores::UsageBucketSet.new(totals: {[create(:standard_charge).id, ""] => totals}) }

      it "serves no usage for this one, the written window proving the pipeline is not lagging" do
        expect(store).to be_a(Events::Stores::UsageBucketStore)
        expect(store.sum.value).to eq(0)
      end
    end

    context "when the prefetch refused the window" do
      before do
        allow(RealtimeUsage::FetchBucketsService).to receive(:call)
          .and_return(RealtimeUsage::FetchBucketsService::Result.new)
      end

      it "reads events, as nothing was fetched to serve from" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "when the prefetch failed to read clickhouse" do
      let(:failed_result) do
        RealtimeUsage::FetchBucketsService::Result.new
          .service_failure!(code: "usage_buckets_read_failure", message: "connection reset")
      end

      before do
        allow(RealtimeUsage::FetchBucketsService).to receive(:call).and_return(failed_result)
      end

      it "reads events rather than raising, as an unreachable clickhouse makes usage slow, not broken" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "when the window is frozen at a past timestamp" do
      let(:boundaries) do
        {from_datetime: Time.current.beginning_of_month, to_datetime: Time.current, max_timestamp: 1.hour.ago}
      end

      it "reads events, without asking clickhouse for buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
      end
    end

    context "with a presentation breakdown" do
      let(:filters) { {presentation_by: ["region"]} }

      it "reads events, which the breakdown queries anyway" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "when the read is restricted to some pricing group values" do
      subject(:provider) do
        described_class.new(
          organization:,
          billing_context:,
          serve_current_usage_from_buckets: true,
          boundaries: billing_boundaries,
          usage_filters: UsageFilters.new(filter_by_group: {"region" => "us"})
        )
      end

      it "reads events, because the totals answer for the whole charge" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
      end
    end

    context "when the store is asked for another window than the one prefetched" do
      let(:other_window) { boundaries.merge(to_datetime: boundaries[:to_datetime] + 1.day) }

      it "reads events, as the buckets cover the window they were fetched for" do
        expect(provider.store_for(metered_item:, boundaries: other_window)).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
      end
    end

    context "when the provider was built without a window" do
      subject(:provider) do
        described_class.new(organization:, billing_context:, serve_current_usage_from_buckets: true)
      end

      it "reads events, having no window to have fetched buckets for" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with wallet targeting enabled", :premium do
      let(:organization) do
        create(
          :organization,
          :serving_realtime_usage,
          clickhouse_events_store: true,
          feature_flags: ["realtime_usage"],
          premium_integrations: ["events_targeting_wallets"]
        )
      end

      context "with a charge accepting a target wallet, last edited before the window" do
        let(:charge) do
          create(
            :standard_charge,
            plan: subscription.plan, billable_metric:, accepts_target_wallet: true,
            updated_at: boundaries[:from_datetime] - 1.second
          )
        end

        it "wraps the store in the bucket-backed one" do
          expect(store).to be_a(Events::Stores::UsageBucketStore)
        end
      end

      context "with a charge accepting a target wallet, edited inside the window" do
        let(:charge) do
          create(
            :standard_charge,
            plan: subscription.plan, billable_metric:, accepts_target_wallet: true,
            updated_at: boundaries[:from_datetime] + 1.second
          )
        end

        it "reads events, because buckets written before it accepted the wallet hold no wallet code" do
          expect(store).to be_a(Events::Stores::ClickhouseStore)
        end
      end

      context "with a charge not accepting a target wallet, edited inside the window" do
        let(:charge) do
          create(:standard_charge, plan: subscription.plan, billable_metric:, updated_at: boundaries[:from_datetime] + 1.second)
        end

        it "wraps the store in the bucket-backed one" do
          expect(store).to be_a(Events::Stores::UsageBucketStore)
        end
      end
    end

    context "with a billing segment" do
      let(:metered_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: billing_segment) }
      let(:billing_segment) { create(:billing_segment) }

      it "reads events, because the buckets are keyed by charge" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    describe "#serves_whole_charge_from_buckets?" do
      subject(:serves_whole_charge) do
        provider.serves_whole_charge_from_buckets?(metered_item:, boundaries:)
      end

      let(:pricing_bucket_filter) { create(:charge_filter, charge:) }

      # The pre-filtering of a charge this accepts is resolved from the buckets, so a pricing
      # bucket the store then delegates would be zeroed by a list that never saw its events.
      it "is true only when the store serves every pricing bucket of that charge" do
        expect(serves_whole_charge).to be(true)
        expect(store).to be_a(Events::Stores::UsageBucketStore)
        expect(provider.store_for(metered_item:, boundaries:, filters: {charge_filter: pricing_bucket_filter}))
          .to be_a(Events::Stores::UsageBucketStore)
      end

      context "with a presentation breakdown on the charge" do
        let(:charge) do
          create(
            :standard_charge,
            plan: subscription.plan,
            billable_metric:,
            properties: {amount: "1", presentation_group_keys: [{"value" => "region"}]}
          )
        end

        # Every pricing bucket of the charge carries the breakdown, which reads events, so the
        # charge is delegated as a whole rather than one bucket at a time.
        it "is false, and the store delegates that charge as well" do
          expect(serves_whole_charge).to be(false)
          expect(provider.store_for(metered_item:, boundaries:, filters: {presentation_by: ["region"]}))
            .to be_a(Events::Stores::ClickhouseStore)
        end

        context "when the caller asked for no breakdown at all" do
          subject(:provider) do
            described_class.new(
              organization:,
              billing_context:,
              serve_current_usage_from_buckets: true,
              boundaries: billing_boundaries,
              usage_filters: UsageFilters::WITHOUT_PRESENTATION_FILTER,
              charges: [charge]
            )
          end

          # The wallet refresh narrows the breakdown to nothing, so no pricing bucket of the charge
          # reads an event and the buckets answer the charge whole.
          it "is true, as the store serves that charge" do
            expect(serves_whole_charge).to be(true)
            expect(provider.store_for(metered_item:, boundaries:, filters: {presentation_by: []}))
              .to be_a(Events::Stores::UsageBucketStore)
          end
        end
      end

      context "with a charge the buckets cannot answer" do
        let(:charge) { create(:percentage_charge, plan: subscription.plan, billable_metric:) }

        it "is false, without reading clickhouse" do
          expect(serves_whole_charge).to be(false)
          expect(RealtimeUsage::FetchBucketsService).not_to have_received(:call)
        end
      end
    end

    describe "#precomputed_filter_ids" do
      subject(:precomputed_filter_ids) { provider.precomputed_filter_ids(charge_id: charge.id) }

      let(:charge_filter) { create(:charge_filter, charge:) }
      let(:bucket_set) do
        Events::Stores::UsageBucketSet.new(
          totals: {[charge.id, ""] => totals, [charge.id, charge_filter.id] => totals}
        )
      end

      it "returns the filters of the charge the buckets hold usage for, the default one as nil" do
        expect(precomputed_filter_ids).to match_array([nil, charge_filter.id])
      end

      context "when the buckets hold nothing for the charge" do
        let(:bucket_set) { Events::Stores::UsageBucketSet.new(totals: {[create(:standard_charge).id, ""] => totals}) }

        it "returns no filter, which leaves every fee of the charge at zero units" do
          expect(precomputed_filter_ids).to be_empty
        end
      end

      context "when no bucket was fetched" do
        before do
          allow(RealtimeUsage::FetchBucketsService).to receive(:call)
            .and_return(RealtimeUsage::FetchBucketsService::Result.new)
        end

        it "returns no filter" do
          expect(precomputed_filter_ids).to be_empty
        end
      end
    end
  end

  describe "#store_class" do
    it "resolves the postgres store by default" do
      expect(provider.store_class).to eq(Events::Stores::PostgresStore)
    end

    context "with a clickhouse organization" do
      include_context "with clickhouse availability"

      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it "resolves the clickhouse store" do
        expect(provider.store_class).to eq(Events::Stores::ClickhouseStore)
      end
    end

    context "with an active store override" do
      it "honors the override" do
        Events::Stores::StoreFactory.with_override(store_class: Events::Stores::ClickhouseStore) do
          expect(provider.store_class).to eq(Events::Stores::ClickhouseStore)
        end
      end
    end
  end

  describe "#store_for, with the charge filters scan" do
    include_context "with clickhouse availability"

    let(:organization) do
      create(:organization, clickhouse_events_store: true, feature_flags: ["charge_filters_single_scan"])
    end
    let(:billable_metric) { create(:sum_billable_metric, organization:) }
    let(:charge_filter) { create(:charge_filter, charge:) }
    let(:filters) { {charge_id: charge.id, charge_filter:} }
    let(:store) { provider.store_for(metered_item:, boundaries:, filters:) }

    it "wraps the store of a charge filter" do
      expect(store).to be_a(Events::Stores::ChargeFiltersScanStore)
      expect(store.__getobj__).to be_a(Events::Stores::ClickhouseStore)
      expect(store.precomputed?).to be(false)
    end

    context "with several filters of one charge" do
      before { allow(Events::Stores::ChargeFiltersScan).to receive(:new).and_call_original }

      it "shares one scan between them" do
        store
        provider.store_for(metered_item:, boundaries:, filters: {charge_id: charge.id, charge_filter: ChargeFilter.new(charge:)})

        expect(Events::Stores::ChargeFiltersScan).to have_received(:new).once
      end
    end

    context "with the filters the caller aggregates" do
      before { allow(Events::Stores::ChargeFiltersScan).to receive(:new).and_call_original }

      it "restricts the scan to them" do
        provider.store_for(metered_item:, boundaries:, filters:, aggregated_filter_ids: [charge_filter.id, nil])

        expect(Events::Stores::ChargeFiltersScan).to have_received(:new)
          .with(charge: metered_item.charge, filter_ids: [charge_filter.id, nil], incremental: nil)
      end
    end

    context "with the incremental charge cache" do
      subject(:provider) { described_class.new(organization:, billing_context:, incremental_charge_cache: true) }

      before { allow(Events::Stores::ChargeFiltersScan).to receive(:new).and_call_original }

      it "gives the scan a cache for the subscription's charge" do
        store

        expect(Events::Stores::ChargeFiltersScan).to have_received(:new)
          .with(charge: metered_item.charge, filter_ids: nil, incremental: an_instance_of(Events::Stores::ChargeFiltersScan::IncrementalCache))
      end

      context "without the single scan feature flag" do
        let(:organization) { create(:organization, clickhouse_events_store: true) }

        it "wraps the store of a charge filter" do
          expect(store).to be_a(Events::Stores::ChargeFiltersScanStore)
        end
      end

      context "with a charge without filters" do
        let(:organization) { create(:organization, clickhouse_events_store: true) }
        let(:filters) { {charge_id: charge.id} }

        it "wraps its store" do
          expect(store).to be_a(Events::Stores::ChargeFiltersScanStore)
        end
      end

      context "with a charge whose store does not name its filter" do
        let(:filters) { {charge_id: charge.id} }

        before { charge_filter }

        it "returns the store" do
          expect(store).to be_a(Events::Stores::ClickhouseStore)
        end
      end
    end

    context "without the feature flag" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it "returns the store" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    # The scan's incremental cache reads events_enriched, which the product events pipeline
    # does not write to.
    context "when the organization is on the product events pipeline" do
      let(:organization) do
        create(:organization, clickhouse_events_store: true, feature_flags: %w[charge_filters_single_scan product_catalog])
      end

      before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw" }
      after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

      it "returns the store" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "when the organization reads the postgres events store" do
      let(:organization) { create(:organization, feature_flags: ["charge_filters_single_scan"]) }

      it "returns the store" do
        expect(store).to be_a(Events::Stores::PostgresStore)
      end
    end

    context "without a charge filter" do
      let(:filters) { {charge_id: charge.id} }

      it "returns the store" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with a pay-in-advance event" do
      let(:filters) { {charge_id: charge.id, charge_filter:, event: build(:common_event)} }

      it "returns the store" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "when the store is scoped to one group" do
      let(:filters) { {charge_id: charge.id, charge_filter:, grouped_by_values: {"region" => "us"}} }

      it "returns the store" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with an aggregation the scan does not support" do
      let(:billable_metric) { create(:unique_count_billable_metric, organization:) }

      it "returns the store" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end
  end

  describe "#store_for, with a billing segment" do
    subject(:provider) do
      described_class.new(
        organization:,
        billing_context:,
        serve_current_usage_from_buckets:,
        billing_segments: prefetched_segments
      )
    end

    include_context "with realtime usage availability"

    let(:organization) do
      create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: %w[realtime_usage product_catalog])
    end
    let(:serve_current_usage_from_buckets) { true }
    let(:contract) { create(:contract, organization:) }
    let(:billing_context) { Billing::Context.from(contract:) }
    let(:billable_metric) { create(:sum_billable_metric, organization:) }
    let(:product) { create(:product, :metered, organization:, billable_metric:) }
    let(:billing_timing) { :arrears }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
    let(:billing_segment) do
      build(:billing_segment, organization:, customer: contract.customer, contract:, contract_rate_card:,
        rate_properties: {"amount" => "1"})
    end
    let(:segment_key) { RealtimeUsage::FetchProductBucketsService.segment_key(billing_segment) }
    let(:prefetched_segments) { [billing_segment] }
    let(:segment_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:, max_timestamp:) }
    let(:max_timestamp) { nil }
    let(:segment_boundaries) { segment_item.aggregation_boundaries }
    let(:store) { provider.store_for(metered_item: segment_item, boundaries: segment_boundaries, filters:) }
    let(:filters) { {} }
    let(:last_event_at) { billing_segment.started_at + 1.hour }
    let(:totals) do
      Events::Stores::UsageBucketSet::Totals.new(aggregation_type: "sum", units: BigDecimal("42.5"), events_count: 7, last_event_at:)
    end
    let(:bucket_set) { Events::Stores::UsageBucketSet.new(totals: {[segment_key, ""] => totals}) }
    let(:served_segment_keys) { Set[segment_key] }
    let(:fetch_result) do
      RealtimeUsage::FetchProductBucketsService::Result.new.tap do |result|
        result.usage_buckets = bucket_set
        result.served_segment_keys = served_segment_keys
      end
    end

    before do
      ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
      allow(RealtimeUsage::FetchProductBucketsService).to receive(:call).and_call_original
      allow(RealtimeUsage::FetchProductBucketsService).to receive(:call).with(contract:, billing_segments: [billing_segment])
        .and_return(fetch_result)
    end

    after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

    it "serves the segment from the product buckets, keyed by the segment" do
      expect(store).to be_a(Events::Stores::UsageBucketStore)
      expect(store.sum.value).to eq(BigDecimal("42.5"))
      expect(store.__getobj__).to be_a(Events::Stores::ClickhouseStore)
      expect(provider.may_precompute_charge?(metered_item: segment_item, boundaries: segment_boundaries)).to be(true)
    end

    context "when the contract starts during the segment's first day" do
      let(:contract) { create(:contract, organization:, started_at: Time.current.beginning_of_day + 13.hours) }

      it "serves the segment from the product buckets" do
        expect(store).to be_a(Events::Stores::UsageBucketStore)
      end

      context "when the organization is served from the buckets since that morning" do
        before { organization.update!(realtime_usage_serving_starts_at: contract.started_at - 1.hour) }

        it "serves the segment from the product buckets" do
          expect(store).to be_a(Events::Stores::UsageBucketStore)
        end
      end
    end

    it "reads the buckets once, for every segment it was given" do
      provider.store_for(metered_item: segment_item, boundaries: segment_boundaries)
      provider.store_for(metered_item: segment_item, boundaries: segment_boundaries)

      expect(RealtimeUsage::FetchProductBucketsService).to have_received(:call).once
    end

    context "without the opt-in" do
      let(:serve_current_usage_from_buckets) { false }

      it "reads events, without asking clickhouse for buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchProductBucketsService).not_to have_received(:call)
      end
    end

    context "when the organization is not on the product events pipeline" do
      before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

      it "reads events, as only that pipeline writes the product buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchProductBucketsService).not_to have_received(:call)
      end
    end

    context "with a segment the caller did not prefetch" do
      let(:prefetched_segments) { [build(:billing_segment, organization:, contract:)] }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "when the segment opens before the organization is served from the buckets" do
      before { organization.update!(realtime_usage_serving_starts_at: billing_segment.started_at + 1.second) }

      it "reads events, without asking clickhouse for buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchProductBucketsService).not_to have_received(:call)
      end
    end

    context "with a contract holding segments opened before and after the buckets cover it" do
      let(:covered_segment) do
        build(:billing_segment, organization:, customer: contract.customer, contract:, contract_rate_card:,
          rate_properties: {"amount" => "1"}, started_at: billing_segment.ended_at + 1.second, ended_at: billing_segment.ended_at + 1.month)
      end
      let(:covered_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: covered_segment) }
      let(:covered_key) { RealtimeUsage::FetchProductBucketsService.segment_key(covered_segment) }
      let(:prefetched_segments) { [billing_segment, covered_segment] }
      let(:bucket_set) { Events::Stores::UsageBucketSet.new(totals: {[covered_key, ""] => totals}) }
      let(:served_segment_keys) { Set[segment_key, covered_key] }

      before do
        organization.update!(realtime_usage_serving_starts_at: covered_segment.started_at)
        allow(RealtimeUsage::FetchProductBucketsService).to receive(:call).and_return(fetch_result)
      end

      it "serves only the later one from the buckets" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(provider.store_for(metered_item: covered_item, boundaries: covered_item.aggregation_boundaries))
          .to be_a(Events::Stores::UsageBucketStore)
      end
    end

    context "with a segment the read refused" do
      let(:served_segment_keys) { Set[] }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end

      context "with a captured billing timezone different from the customer's" do
        let(:contract) { create(:contract, organization:, customer: create(:customer, organization:, timezone: "UTC")) }
        let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "America/New_York") }

        it "uses the card's calendar for the event store" do
          expect(store).to be_a(Events::Stores::ClickhouseStore)
          expect(store.billing_context.timezone).to eq("America/New_York")
          expect(provider.billing_context.timezone).to eq("UTC")
        end
      end
    end

    context "when the read failed or found nothing" do
      before do
        allow(RealtimeUsage::FetchProductBucketsService).to receive(:call).with(contract:, billing_segments: [billing_segment])
          .and_return(RealtimeUsage::FetchProductBucketsService::Result.new)
      end

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with another window than the prefetched segment's" do
      let(:segment_boundaries) { segment_item.aggregation_boundaries.merge(from_datetime: billing_segment.started_at + 1.day) }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with an event after the instant priced" do
      let(:max_timestamp) { billing_segment.started_at + 30.minutes }

      it "reads events, which leave out the event sent with a future timestamp" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end

    context "with every event before the instant priced" do
      let(:max_timestamp) { last_event_at }

      it "serves the buckets" do
        expect(store).to be_a(Events::Stores::UsageBucketStore)
      end
    end

    context "with a recurring metric" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

      it "reads events, as the product buckets hold no snapshot to carry the units over" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchProductBucketsService).not_to have_received(:call)
      end
    end

    context "with a card billed in advance" do
      let(:billing_timing) { :advance }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
        expect(RealtimeUsage::FetchProductBucketsService).not_to have_received(:call)
      end
    end

    context "with the event of a pay-in-advance fee" do
      let(:filters) { {event: build(:common_event)} }

      it "reads events" do
        expect(store).to be_a(Events::Stores::ClickhouseStore)
      end
    end
  end
end
