# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::FetchProductBucketsService, clickhouse: {clean_before: true} do
  subject(:fetch) { described_class.call(contract:, billing_segments:) }

  include_context "with realtime usage availability"

  let(:organization) do
    create(:organization, clickhouse_events_store: true, feature_flags: %w[realtime_usage product_catalog])
  end
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
  let(:billable_metric) { create(:sum_billable_metric, organization:) }
  let(:product) { create(:product, :metered, organization:, billable_metric:) }
  let(:rate_card) { create(:rate_card, organization:, product:, currency: "EUR") }
  let(:effective_date) { Date.new(2027, 2, 1) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, billing_anchor_date: effective_date)
  end
  let(:started_at) { Time.zone.parse("2027-02-01") }
  let(:ended_at) { BillingSegment.inclusive_end(Time.zone.parse("2027-03-01")) }
  let(:rate_properties) { {"amount" => "1"} }
  let(:billing_segment) { segment_for(contract_rate_card) }
  let(:billing_segments) { [billing_segment] }

  def segment_for(card, properties: rate_properties, from: started_at, to: ended_at)
    build(:billing_segment, organization:, customer:, contract:, contract_rate_card: card,
      rate_properties: properties, cycle_started_at: from, started_at: from, ended_at: to)
  end

  def create_bucket(bucket:, units: "10.0", events_count: 2, bucket_product: product, **attributes)
    create(
      :clickhouse_product_usage_bucket,
      contract:, product: bucket_product, bucket:, units:, events_count:,
      aggregation_type: "sum", last_event_at: attributes.delete(:last_event_at) || bucket,
      **attributes
    )
  end

  def key_of(segment)
    described_class.segment_key(segment)
  end

  def totals_for(segment, product_filter_id: "")
    fetch.usage_buckets.aggregation_result_for(charge_id: key_of(segment), charge_filter_id: product_filter_id)
  end

  describe "#call" do
    it "sums the buckets of the segment's window, keyed by the segment" do
      create_bucket(bucket: started_at, units: "10.0", events_count: 2, last_event_at: started_at + 10.minutes)
      create_bucket(bucket: Time.zone.parse("2027-02-28 23:45"), units: "5.5", events_count: 1,
        last_event_at: Time.zone.parse("2027-02-28 23:50"))
      create_bucket(bucket: started_at - 15.minutes, units: "99.0", events_count: 9)
      create_bucket(bucket: Time.zone.parse("2027-03-01"), units: "99.0", events_count: 9)

      totals = totals_for(billing_segment)

      expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
      expect(totals.value).to eq(BigDecimal("15.5")) # 10.0 + 5.5, the buckets either side of the window left out
      expect(totals.events_count).to eq(3)
      # The latest event of the window, which the provider checks against the priced instant.
      expect(fetch.usage_buckets.last_event_at_for(charge_id: key_of(billing_segment), charge_filter_id: ""))
        .to eq(Time.zone.parse("2027-02-28 23:50"))
    end

    context "with a segment without rows next to one with rows" do
      let(:other_product) { create(:product, :metered, organization:, billable_metric:) }
      let(:other_segment) do
        segment_for(create(:contract_rate_card, organization:, contract:, effective_date:, billing_anchor_date: effective_date,
          rate_card: create(:rate_card, organization:, product: other_product, currency: "EUR")))
      end
      let(:billing_segments) { [billing_segment, other_segment] }

      it "serves both, the empty one a zero, as the check of an empty read is for the whole read" do
        create_bucket(bucket: started_at)

        expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment), key_of(other_segment))
        expect(totals_for(other_segment).value).to be_zero
      end
    end

    context "with a customer on a local timezone" do
      # The segment opens on the customer's midnight, 05:00 UTC in New York.
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
      let(:started_at) { Time.zone.parse("2027-02-01 05:00") }
      let(:ended_at) { BillingSegment.inclusive_end(Time.zone.parse("2027-03-01 05:00")) }

      it "reads the buckets from the local midnight" do
        create_bucket(bucket: Time.zone.parse("2027-02-01 04:45"), units: "99.0") # January, locally
        create_bucket(bucket: Time.zone.parse("2027-02-01 05:00"), units: "10.0")

        expect(totals_for(billing_segment).value).to eq(BigDecimal("10.0"))
      end
    end

    it "bills only the rows matching no filter on a card without one" do
      product_filter = travel_to(1.day.ago) { create(:product_filter, :with_values, organization:, product:) }
      create_bucket(bucket: started_at, units: "10.0")
      create_bucket(bucket: started_at, units: "3.0", product_filters: [product_filter])

      expect(totals_for(billing_segment).value).to eq(BigDecimal("10.0"))
    end

    it "ignores the buckets of other contracts and the ones the sink deleted" do
      create_bucket(bucket: started_at, units: "10.0", events_count: 2)
      create_bucket(bucket: started_at + 15.minutes, units: "4.0", events_count: 1, is_deleted: 1)
      create(:clickhouse_product_usage_bucket, contract: create(:contract, organization:), product:,
        bucket: started_at, units: "8.0", aggregation_type: "sum")

      expect(totals_for(billing_segment).value).to eq(BigDecimal("10.0"))
    end

    it "reads with FINAL, so a re-upserted bucket is not counted twice" do
      create_bucket(bucket: started_at, units: "10.0", events_count: 2)
      create_bucket(bucket: started_at, units: "12.0", events_count: 3)

      expect(totals_for(billing_segment).value).to eq(BigDecimal("12.0"))
    end

    it "reads nothing when no row covers the segments, as a lagging pipeline writes none either" do
      create_bucket(bucket: started_at - 1.day)

      expect(fetch).to be_success
      expect(fetch.usage_buckets).to be_nil
    end

    context "with overlapping product filters" do
      # An event in the EU on the free tier matches both filters. Without prices, region = eu
      # wins: one value against tier's two.
      let(:region_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
      let(:tier_filter) { create(:billable_metric_filter, billable_metric:, key: "tier", values: %w[free premium]) }
      let(:eu_filter) { filter_on(region_filter, "eu") }
      let(:any_tier_filter) { filter_on(tier_filter, nil) }
      let(:eu_card) { filtered_card(eu_filter, eu_effective_date) }
      let(:any_tier_card) { filtered_card(any_tier_filter, effective_date) }
      let(:eu_effective_date) { effective_date }
      let(:eu_segment) { segment_for(eu_card) }
      let(:any_tier_segment) { segment_for(any_tier_card) }
      let(:billing_segments) { [eu_segment, any_tier_segment] }

      def filter_on(metric_filter, value)
        create(:product_filter, organization:, product:).tap do |filter|
          create(:product_filter_value, organization:, product_filter: filter, billable_metric_filter: metric_filter, value:)
        end
      end

      def filtered_card(product_filter, card_effective_date)
        filtered_rate_card = create(:rate_card, organization:, product:, product_filter:, currency: "EUR")
        create(:contract_rate_card, organization:, contract:, rate_card: filtered_rate_card,
          effective_date: card_effective_date, billing_anchor_date: card_effective_date)
      end

      before do
        create_bucket(bucket: started_at, units: "10.0", product_filters: [eu_filter, any_tier_filter])
        create_bucket(bucket: started_at, units: "3.0", product_filters: [any_tier_filter])
      end

      it "bills the rows matching both on the filter Rails picks for the segment" do
        expect(totals_for(eu_segment, product_filter_id: eu_filter.id).value).to eq(BigDecimal("10.0"))
        expect(totals_for(any_tier_segment, product_filter_id: any_tier_filter.id).value).to eq(BigDecimal("3.0"))
      end

      context "when the better filter's card starts after the segment" do
        let(:eu_effective_date) { Date.new(2027, 3, 1) }
        let(:billing_segments) { [any_tier_segment] }

        it "bills them on the filter the segment prices" do
          # Only tier = any is priced in February (BillingSegment#priced_product_filter_ids).
          expect(totals_for(any_tier_segment, product_filter_id: any_tier_filter.id).value).to eq(BigDecimal("13.0")) # 10.0 + 3.0
        end
      end
    end

    context "with two segments of one cycle-scoped card" do
      # One obligation over February, split on the 15th by a rate change: each segment reads its
      # own window, never the cycle's.
      let(:mid_cycle) { Time.zone.parse("2027-02-15") }
      let(:first_half) { segment_for(contract_rate_card, to: BillingSegment.inclusive_end(mid_cycle)) }
      let(:second_half) { segment_for(contract_rate_card, from: mid_cycle) }
      let(:billing_segments) { [first_half, second_half] }

      it "keys and sums each segment apart" do
        create_bucket(bucket: started_at, units: "1.0")
        create_bucket(bucket: Time.zone.parse("2027-02-20"), units: "2.0")

        expect(totals_for(first_half).value).to eq(BigDecimal("1.0"))
        expect(totals_for(second_half).value).to eq(BigDecimal("2.0"))
      end
    end

    context "with segments of one product on different windows" do
      let(:other_rate_card) { create(:rate_card, organization:, product:, currency: "EUR") }
      let(:other_contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, rate_card: other_rate_card, effective_date:,
          billing_anchor_date: Date.new(2027, 2, 15))
      end
      let(:other_segment) do
        segment_for(other_contract_rate_card, from: Time.zone.parse("2027-02-15"), to: BillingSegment.inclusive_end(Time.zone.parse("2027-03-15")))
      end
      let(:billing_segments) { [billing_segment, other_segment] }

      it "sums each segment over its own window" do
        create_bucket(bucket: started_at, units: "1.0")
        create_bucket(bucket: Time.zone.parse("2027-02-20"), units: "2.0")
        create_bucket(bucket: Time.zone.parse("2027-03-10"), units: "4.0")

        expect(totals_for(billing_segment).value).to eq(BigDecimal("3.0")) # 1.0 + 2.0
        expect(totals_for(other_segment).value).to eq(BigDecimal("6.0")) # 2.0 + 4.0
      end
    end

    context "with a window off the bucket walls" do
      let(:started_at) { Time.zone.parse("2027-02-01 10:07") }

      it "reads nothing, as a bucket is summed whole" do
        create_bucket(bucket: Time.zone.parse("2027-02-01 10:00"))

        expect(fetch.usage_buckets).to be_nil
      end
    end

    context "with a card the buckets cannot price" do
      let(:rate_card) { create(:rate_card, organization:, product:, currency: "EUR", billing_timing: "advance") }

      it "reads nothing" do
        create_bucket(bucket: started_at)

        expect(fetch.usage_buckets).to be_nil
      end
    end

    context "with pricing group keys" do
      let(:rate_properties) { {"amount" => "1", "pricing_group_keys" => ["region"]} }

      it "returns one result per group, regrouped on the segment's keys" do
        create_bucket(bucket: started_at, units: "10.0", events_count: 2, grouped_by: {"region" => "eu"}.to_json)
        create_bucket(bucket: started_at, units: "1.0", events_count: 1, grouped_by: {"region" => ""}.to_json)
        create_bucket(bucket: started_at + 15.minutes, units: "4.0", events_count: 1, grouped_by: {"region" => "", "model" => "a"}.to_json)

        grouped = fetch.usage_buckets.grouped_aggregation_results_for(charge_id: key_of(billing_segment), charge_filter_id: "")

        expect(grouped.map { [it.groups, it.value, it.events_count] }).to match_array(
          [
            [{"region" => "eu"}, BigDecimal("10.0"), 2],
            [{"region" => nil}, BigDecimal("5.0"), 2] # the empty value (1.0) and the row grouped by another key too (4.0)
          ]
        )
      end

      context "when a row was written without one of a segment's keys" do
        let(:other_product) { create(:product, :metered, organization:, billable_metric:) }
        let(:other_contract_rate_card) do
          create(:contract_rate_card, organization:, contract:, effective_date:, billing_anchor_date: effective_date,
            rate_card: create(:rate_card, organization:, product: other_product, currency: "EUR"))
        end
        let(:other_segment) { segment_for(other_contract_rate_card, properties: {"amount" => "1"}) }
        let(:billing_segments) { [billing_segment, other_segment] }

        it "refuses that segment only" do
          create_bucket(bucket: started_at, grouped_by: {"region" => "eu"}.to_json)
          create_bucket(bucket: started_at + 15.minutes, grouped_by: "{}")
          create_bucket(bucket: started_at, bucket_product: other_product, units: "7.0")

          expect(fetch.served_segment_keys).to contain_exactly(key_of(other_segment))
          expect(fetch.usage_buckets.aggregation_result_for(charge_id: key_of(billing_segment), charge_filter_id: "").value).to be_zero
          expect(totals_for(other_segment).value).to eq(BigDecimal("7.0"))
        end
      end
    end

    context "with a max aggregation" do
      let(:billable_metric) { create(:max_billable_metric, organization:) }

      it "takes the greatest units across the window" do
        create_bucket(bucket: started_at, units: "10.0", aggregation_type: "max")
        create_bucket(bucket: started_at + 15.minutes, units: "4.0", aggregation_type: "max")

        expect(totals_for(billing_segment).value).to eq(BigDecimal("10.0"))
      end
    end

    context "when a row was written under another aggregation type" do
      it "refuses the segment, as the metric changed under the buckets" do
        create_bucket(bucket: started_at, units: "10.0", aggregation_type: "count")

        expect(fetch.served_segment_keys).to be_empty
      end
    end

    describe "changes made after the segment opened" do
      before { create_bucket(bucket: started_at) }

      it "serves a segment whose dimensions only changed before it" do
        expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
      end

      it "refuses a segment whose product the contract gained after it opened" do
        contract_rate_card.update_column(:created_at, started_at + 1.hour) # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      it "still serves a segment when a card was added for a product the contract already had" do
        contract_rate_card
        travel_to(started_at + 1.hour) do
          create(:contract_rate_card, organization:, contract:, effective_date:, billing_anchor_date: effective_date,
            rate_card: create(:rate_card, organization:, product:, currency: "EUR"))
        end

        expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
      end

      it "refuses a segment when a product filter was created after it opened" do
        travel_to(started_at + 1.hour) { create(:product_filter, :with_values, organization:, product:) }

        expect(fetch.usage_buckets).to be_nil
      end

      it "refuses a segment when a product filter was deleted after it opened" do
        product_filter = create(:product_filter, :with_values, organization:, product:)
        product_filter.update_columns(deleted_at: started_at + 1.hour) # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      it "serves a segment whose metric was edited after it opened, as the fields the pipeline reads stay locked" do
        pipeline_fields = %w[code aggregation_type field_name expression recurring]
        read_before_edit = billable_metric.attributes.slice(*pipeline_fields)
        travel_to(started_at + 1.hour) do
          BillableMetrics::UpdateService.call!(
            billable_metric:,
            params: {name: "Renamed", description: "Edited", code: "other_code", aggregation_type: "max_agg",
                     field_name: "other_field", expression: "1 + 1", recurring: true}
          )
        end

        expect(billable_metric.reload).to have_attributes(name: "Renamed", **read_before_edit.symbolize_keys)
        expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
      end

      it "serves a segment whose product was edited after it opened" do
        travel_to(started_at + 1.hour) do
          Products::UpdateService.call!(product:, params: {name: "Renamed", description: "Edited"})
        end

        expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
      end

      it "refuses a segment when the metric was discarded after it opened" do
        billable_metric.update_columns(deleted_at: started_at + 1.hour) # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      it "refuses a segment when the product was discarded after it opened" do
        product.update_columns(deleted_at: started_at + 1.hour) # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      it "refuses a segment when a product filter value was edited after it opened" do
        product_filter = create(:product_filter, :with_values, organization:, product:)
        travel_to(started_at + 1.hour) { product_filter.values.first.touch } # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      it "refuses a segment when a metric filter was edited after it opened" do
        metric_filter = create(:billable_metric_filter, billable_metric:)
        travel_to(started_at + 1.hour) { metric_filter.touch } # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      it "refuses a segment when the change lands just before it, within the replication lag" do
        billable_metric.update_columns(deleted_at: started_at - 5.minutes) # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      it "serves a segment when the change lands exactly at the margin" do
        billable_metric.update_columns(deleted_at: started_at - described_class::DIMENSION_CHANGE_MARGIN) # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
      end

      it "refuses a segment when the change lands one second inside the margin" do
        billable_metric.update_columns(deleted_at: started_at - described_class::DIMENSION_CHANGE_MARGIN + 1.second) # rubocop:disable Rails/SkipsModelValidations

        expect(fetch.usage_buckets).to be_nil
      end

      context "with a contract created after its first segment opened" do
        # The segment opens at midnight; the contract and its card are created at 14:00, starting then.
        let(:created_at) { Time.zone.parse("2027-02-01 14:00") }
        let(:contract_started_at) { created_at }
        let(:card_created_at) { created_at + 1.second }
        let(:now) { created_at + 1.hour }
        let(:contract) do
          travel_to(created_at) { create(:contract, organization:, customer:, started_at: contract_started_at) }
        end
        let(:contract_rate_card) do
          travel_to(card_created_at) do
            create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, billing_anchor_date: effective_date)
          end
        end

        before { travel_to(now) }

        def create_event(timestamp:, enriched_at:, external_contract_id: contract.external_id)
          create(:clickhouse_product_events_enriched, organization:, external_contract_id:,
            code: billable_metric.code, timestamp:, enriched_at:)
        end

        it "serves the segment when no event was processed before the contract existed" do
          create_event(timestamp: created_at + 10.minutes, enriched_at: created_at + 10.minutes)
          create_event(timestamp: created_at - 1.hour, enriched_at: created_at - 1.hour,
            external_contract_id: "another_contract")

          expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
        end

        it "refuses the segment when an event in it was processed before the contract existed" do
          create_event(timestamp: created_at - 1.hour, enriched_at: created_at - 1.hour)

          expect(fetch.usage_buckets).to be_nil
        end

        it "serves the segment when the event processed before the contract is timestamped before the segment" do
          create_event(timestamp: started_at - 1.minute, enriched_at: created_at - 1.hour)

          expect(fetch.served_segment_keys).to contain_exactly(key_of(billing_segment))
        end

        it "refuses the segment when an event processed before the contract is timestamped up to a day ahead" do
          create_event(timestamp: created_at + 23.hours, enriched_at: created_at - 1.hour)

          expect(fetch.usage_buckets).to be_nil
        end

        context "when the contract was created less than the margin ago" do
          let(:now) { created_at + described_class::DIMENSION_CHANGE_MARGIN - 1.second }

          it "refuses the segment, as events received just before may not have landed yet" do
            expect(fetch.usage_buckets).to be_nil
          end
        end

        context "when the contract is backdated" do
          let(:contract_started_at) { created_at - described_class::DIMENSION_CHANGE_MARGIN - 1.second }

          it "refuses the segment without looking for early events" do
            allow(Clickhouse::ProductEventsEnriched).to receive(:where).and_call_original

            expect(fetch.usage_buckets).to be_nil
            expect(Clickhouse::ProductEventsEnriched).not_to have_received(:where)
          end
        end

        context "when the card was added after the contract's creation" do
          let(:card_created_at) { created_at + described_class::CREATED_WITH_CONTRACT_MARGIN + 1.second }

          it "refuses the segment" do
            expect(fetch.usage_buckets).to be_nil
          end
        end

        context "when the check cannot read ClickHouse" do
          before do
            allow(Clickhouse::ProductEventsEnriched).to receive(:where).and_raise(ActiveRecord::ConnectionNotEstablished)
            allow(Sentry).to receive(:capture_exception)
          end

          it "refuses the segment" do
            expect(fetch).to be_success
            expect(fetch.usage_buckets).to be_nil
            expect(Sentry).to have_received(:capture_exception).with(an_instance_of(ActiveRecord::ConnectionNotEstablished))
          end
        end

        context "with a cache", cache: :memory do
          it "looks for early events once" do
            allow(Clickhouse::ProductEventsEnriched).to receive(:where).and_call_original

            2.times { described_class.call(contract:, billing_segments:) }

            expect(Clickhouse::ProductEventsEnriched).to have_received(:where).once
          end
        end
      end
    end

    context "without any segment" do
      let(:billing_segments) { [] }

      it "reads nothing" do
        expect(fetch.usage_buckets).to be_nil
      end
    end

    context "when realtime usage is disabled for the organization" do
      let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: %w[product_catalog]) }

      it "reads nothing" do
        create_bucket(bucket: started_at)

        expect(fetch.usage_buckets).to be_nil
      end
    end

    context "when clickhouse is unreachable" do
      before do
        allow(Clickhouse::ProductUsageBucket).to receive(:where).and_raise(ActiveRecord::ConnectionNotEstablished)
        allow(Sentry).to receive(:capture_exception)
      end

      it "fails, so the caller knows the buckets were not read rather than empty" do
        expect(fetch).to be_failure
        expect(fetch.error.code).to eq("usage_buckets_read_failure")
        expect(fetch.usage_buckets).to be_nil
        expect(Sentry).to have_received(:capture_exception).with(an_instance_of(ActiveRecord::ConnectionNotEstablished))
      end
    end
  end
end
