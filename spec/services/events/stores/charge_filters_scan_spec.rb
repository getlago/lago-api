# frozen_string_literal: true

require "rails_helper"

RSpec.describe Events::Stores::ChargeFiltersScan, clickhouse: true do
  subject(:scan) { described_class.new(charge: loaded_charge) }

  let(:organization) { create(:organization) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "value") }
  let(:plan) { create(:plan, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, customer:, plan:, started_at: Time.zone.parse("2026-01-01")) }
  let(:billing_context) { Billing::Context.from(subscription:) }
  let(:boundaries) do
    {
      from_datetime: Time.zone.parse("2026-09-01"),
      to_datetime: Time.zone.parse("2026-09-30").end_of_day,
      charges_duration: 30
    }
  end

  let(:charge_properties) { {"amount" => "1"} }
  let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:, properties: charge_properties) }

  let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[us eu apac]) }
  let(:model) { create(:billable_metric_filter, billable_metric:, key: "model", values: %w[a b c]) }

  let(:filter_values) do
    {
      us: {region => %w[us]},
      us_a: {region => %w[us], model => %w[a]},
      b: {model => %w[b]},
      any_region_c: {region => [ChargeFilterValue::ALL_FILTER_VALUES], model => %w[c]}
    }
  end
  let(:filter_properties) { {} }

  let(:events) do
    [
      [{"region" => "us", "model" => "a", "user" => "u1"}, 1],
      [{"region" => "us", "model" => "a", "user" => "u2"}, 2],
      [{"region" => "us", "model" => "b", "user" => "u1"}, 4],
      [{"region" => "us", "model" => "c"}, 8],
      [{"region" => "eu", "model" => "a"}, 16],
      [{"region" => "eu", "model" => "b", "user" => "u2"}, 32],
      [{"region" => "eu", "model" => "c"}, 64],
      [{"region" => "apac"}, 128],
      [{"user" => "u1"}, 256]
    ]
  end

  # Fees::ChargeService reads the charges with their filters preloaded, in one order.
  let(:loaded_charge) { Charge.includes(filters: {values: :billable_metric_filter}).find(charge.id) }
  let(:pricing_buckets) { Fees::ChargeService::Sources::Charge.new(charge: loaded_charge, boundaries: nil).pricing_buckets }

  before do
    filter_values.each do |name, values|
      charge_filter = create(:charge_filter, charge:, properties: charge_properties.merge(filter_properties.fetch(name, {})))

      values.each do |billable_metric_filter, filter_values|
        create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: filter_values)
      end
    end

    rows = events.map.with_index do |(properties, value), index|
      {
        transaction_id: "tr_#{index}",
        organization_id: organization.id,
        external_subscription_id: subscription.external_id,
        code: billable_metric.code,
        timestamp: boundaries[:from_datetime] + index.hours,
        properties: properties.merge("value" => value.to_s),
        value: value.to_s,
        decimal_value: value.to_d,
        enriched_at: Time.current
      }
    end
    Clickhouse::EventsEnriched.insert_all(rows) # rubocop:disable Rails/SkipsModelValidations
  end

  # The store Fees::ChargeService gives the aggregator of each filter.
  def filter_store(item)
    matching_and_ignored = item.matching_and_ignored_filters

    Events::Stores::ClickhouseStore.new(
      code: billable_metric.code,
      billing_context:,
      boundaries:,
      filters: {
        charge_id: charge.id,
        charge_filter: item.charge_filter,
        grouped_by: item.pricing_group_keys.presence,
        matching_filters: matching_and_ignored.matching_filters,
        ignored_filters: matching_and_ignored.ignored_filters
      }
    ).tap do |store|
      store.numeric_property = true
      store.aggregation_property = billable_metric.field_name
    end
  end

  def scanned_store(item)
    Events::Stores::ChargeFiltersScanStore.new(filter_store(item), scan:)
  end

  def sorted(grouped_results)
    grouped_results.map(&:to_h).sort_by { it[:groups].to_a.map { |pair| pair.map(&:to_s) } }
  end

  shared_examples "the filter stores" do
    it "sums every filter as its own store does" do
      pricing_buckets.each do |item|
        expect(scanned_store(item).sum).to eq(filter_store(item).sum)
      end
    end

    it "counts every filter as its own store does" do
      pricing_buckets.each do |item|
        expect(scanned_store(item).count).to eq(filter_store(item).count)
      end
    end
  end

  describe "the attribution of the events" do
    it_behaves_like "the filter stores"

    it "reads the events once for every filter of the charge" do
      allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_call_original

      pricing_buckets.each { scanned_store(it).sum }

      expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).once
    end

    it "counts an event in the one filter it is billed on" do
      totals = pricing_buckets.to_h { [it.charge_filter.id, scanned_store(it).sum.value] }

      expect(totals.values).to match_array([4, 3, 32, 72, 144 + 256])
    end

    context "with a question mark in a filter key" do
      let(:region) { create(:billable_metric_filter, billable_metric:, key: "region?", values: %w[us eu apac]) }
      let(:events) { super().map { |properties, value| [properties.transform_keys("region" => "region?"), value] } }

      it_behaves_like "the filter stores"
    end

    context "with a backslash in a filter key and its values" do
      let(:region) { create(:billable_metric_filter, billable_metric:, key: "region\\", values: ["us\\", "eu", "apac"]) }
      let(:filter_values) { super().merge(us: {region => ["us\\"]}, us_a: {region => ["us\\"], model => %w[a]}) }
      let(:events) do
        super().map do |properties, value|
          properties = properties.transform_keys("region" => "region\\")
          properties["region\\"] = "us\\" if properties["region\\"] == "us"
          [properties, value]
        end
      end

      it_behaves_like "the filter stores"

      it "counts an event in the one filter it is billed on" do
        totals = pricing_buckets.to_h { [it.charge_filter.id, scanned_store(it).sum.value] }

        expect(totals.values).to match_array([4, 3, 32, 72, 144 + 256])
      end
    end

    context "with a duplicated event" do
      before do
        Clickhouse::EventsEnriched.create!(
          transaction_id: "tr_0",
          organization_id: organization.id,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: boundaries[:from_datetime],
          properties: {"region" => "eu", "model" => "a", "value" => "1"},
          value: "1",
          decimal_value: 1,
          enriched_at: Time.current + 1.second
        )
      end

      it_behaves_like "the filter stores"
    end
  end

  describe "the batches of filters" do
    before do
      stub_const("#{described_class}::FILTERS_PER_SCAN", 2)
      allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_call_original
    end

    it_behaves_like "the filter stores"

    it "reads the events once per batch" do
      pricing_buckets.each { scanned_store(it).sum }

      expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).exactly(3).times
    end

    it "reads only the batch of the filter it aggregates" do
      scanned_store(pricing_buckets.last).sum

      expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).once
    end
  end

  describe "the filters to aggregate" do
    subject(:scan) { described_class.new(charge: loaded_charge, filter_ids:) }

    # The first filter of the charge and the default bucket, which a batch of two would read apart.
    let(:kept) { [pricing_buckets.first, pricing_buckets.last] }
    let(:left_out) { pricing_buckets - kept }
    let(:filter_ids) { kept.map { it.charge_filter.id } }
    let(:queries) { [] }

    before do
      stub_const("#{described_class}::FILTERS_PER_SCAN", 2)
      allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_call_original
    end

    def record_queries(&)
      ActiveSupport::Notifications.subscribed(->(*, payload) { queries << payload[:sql] }, "sql.active_record", &)
    end

    it "sums and counts them as their own stores do" do
      kept.each do |item|
        expect(scanned_store(item).sum).to eq(filter_store(item).sum)
        expect(scanned_store(item).count).to eq(filter_store(item).count)
      end
    end

    it "reads them in one batch, however far apart they are in the charge" do
      kept.each { scanned_store(it).sum }

      expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).once
    end

    it "attributes the events to them only" do
      record_queries { scanned_store(kept.first).sum }

      expect(queries.grep(/ARRAY JOIN/).sole.scan("if(").size).to eq(kept.size)
    end

    it "leaves the filters left out to their own store" do
      left_out.each do |item|
        expect(scan.covers?(filter_store(item))).to be(false)
        expect(scanned_store(item).sum).to eq(filter_store(item).sum)
      end
    end

    context "without any filter" do
      let(:filter_ids) { [] }

      it "covers no store" do
        expect(pricing_buckets.map { scan.covers?(filter_store(it)) }).to all(be(false))
      end
    end
  end

  describe "the windows" do
    before do
      Clickhouse::EventsEnriched.create!(
        transaction_id: "tr_previous_period",
        organization_id: organization.id,
        external_subscription_id: subscription.external_id,
        code: billable_metric.code,
        timestamp: boundaries[:from_datetime] - 10.days,
        properties: {"region" => "us", "value" => "512"},
        value: "512",
        decimal_value: 512,
        enriched_at: Time.current
      )
    end

    it "reads the events of the store's window" do
      item = pricing_buckets.find { it.charge_filter.persisted? && it.charge_filter.to_h == {"region" => ["us"]} }

      expect(scanned_store(item).sum.value).to eq(4)
    end

    context "without a lower boundary" do
      it "reads the events from the start, as recurring metrics do" do
        pricing_buckets.each do |item|
          scanned = scanned_store(item).tap { it.use_from_boundary = false }
          store = filter_store(item).tap { it.use_from_boundary = false }

          expect(scanned.sum).to eq(store.sum)
        end
      end

      it "includes the events before the window" do
        item = pricing_buckets.find { it.charge_filter.persisted? && it.charge_filter.to_h == {"region" => ["us"]} }
        scanned = scanned_store(item).tap { it.use_from_boundary = false }

        expect(scanned.sum.value).to eq(4 + 512)
      end
    end
  end

  describe "the groups" do
    let(:charge_properties) { {"amount" => "1", "pricing_group_keys" => ["user"]} }
    let(:filter_properties) { {us_a: {"pricing_group_keys" => %w[user model]}, b: {"pricing_group_keys" => []}} }

    it "groups every filter by its own keys as its own store does" do
      pricing_buckets.each do |item|
        store = filter_store(item)
        next if store.grouped_by.blank?

        expect(sorted(scanned_store(item).grouped_sum)).to eq(sorted(store.grouped_sum))
        expect(sorted(scanned_store(item).grouped_count)).to eq(sorted(store.grouped_count))
      end
    end

    it "sums the filters without groups as their own store does" do
      pricing_buckets.each do |item|
        expect(scanned_store(item).sum).to eq(filter_store(item).sum)
      end
    end
  end

  describe "a recurring sum" do
    let(:charge_properties) { {"amount" => "1", "pricing_group_keys" => ["user"]} }
    let(:watermark) { (Time.current + 1.minute).floor(3) }

    before do
      Clickhouse::EventsEnriched.create!(
        transaction_id: "tr_late",
        organization_id: organization.id,
        external_subscription_id: subscription.external_id,
        code: billable_metric.code,
        timestamp: boundaries[:from_datetime] - 10.days,
        properties: {"region" => "us", "user" => "u1", "value" => "512"},
        value: "512",
        decimal_value: 512,
        enriched_at: watermark + 1.minute
      )
    end

    def recurring(store)
      store.tap { it.use_from_boundary = false }
    end

    it "answers every filter as its own store does" do
      pricing_buckets.each do |item|
        scanned = recurring(scanned_store(item))
        store = recurring(filter_store(item))

        expect(scanned.recurring_sum(watermark:)).to eq(store.recurring_sum(watermark:))
        expect(sorted(scanned.grouped_recurring_sum(watermark:))).to eq(sorted(store.grouped_recurring_sum(watermark:)))
      end
    end

    it "leaves the events ingested after the watermark out of the snapshot value and count" do
      item = pricing_buckets.find { it.charge_filter.persisted? && it.charge_filter.to_h == {"region" => ["us"]} }

      expect(recurring(scanned_store(item)).recurring_sum(watermark:)).to eq(
        Events::Stores::BaseStore::RecurringAggregationResult.new(value: 4 + 512, snapshot_value: 4, events_count: 2, snapshot_events_count: 1)
      )
    end

    context "with an event ingested at the watermark" do
      before do
        Clickhouse::EventsEnriched.create!(
          transaction_id: "tr_at_watermark",
          organization_id: organization.id,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: boundaries[:from_datetime] - 5.days,
          properties: {"region" => "us", "user" => "u1", "value" => "64"},
          value: "64",
          decimal_value: 64,
          enriched_at: watermark
        )
      end

      it "keeps the event in the snapshot value and count" do
        item = pricing_buckets.find { it.charge_filter.persisted? && it.charge_filter.to_h == {"region" => ["us"]} }

        expect(recurring(scanned_store(item)).recurring_sum(watermark:)).to eq(
          Events::Stores::BaseStore::RecurringAggregationResult.new(value: 4 + 512 + 64, snapshot_value: 4 + 64, events_count: 3, snapshot_events_count: 2)
        )
      end
    end

    it "reads the events once for every filter of the charge" do
      allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_call_original

      pricing_buckets.each { recurring(scanned_store(it)).recurring_sum(watermark:) }

      expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).once
    end

    context "with the period of the latest snapshots" do
      let(:period) do
        RecurringAggregationSnapshots::FetchService::Period.new(
          to_datetime: boundaries[:from_datetime] + 2.hours,
          watermark: Time.current - 1.minute
        )
      end

      it "leaves the delta to the filter stores" do
        pricing_buckets.each do |item|
          expect(recurring(scanned_store(item)).recurring_sum(watermark:, period:))
            .to eq(recurring(filter_store(item)).recurring_sum(watermark:, period:))
        end
      end
    end

    context "with a count charge" do
      let(:billable_metric) { create(:billable_metric, organization:) }

      it "leaves the recurring sum to the filter stores" do
        expect(pricing_buckets.map { scan.covers?(filter_store(it), :recurring_sum) }).to all(be(false))
      end
    end
  end

  describe "a pre-grouped scan" do
    subject(:scan) { described_class.new(charge: loaded_charge, pregrouped: true) }

    let(:queries) { [] }

    def record_queries(&)
      ActiveSupport::Notifications.subscribed(->(*, payload) { queries << payload[:sql] }, "sql.active_record", &)
    end

    it_behaves_like "the filter stores"

    it "attributes the combinations of the properties the filters read" do
      record_queries { pricing_buckets.each { scanned_store(it).sum } }

      expect(queries.grep(/ARRAY JOIN/).sole).to include("GROUP BY p_0, p_1 )")
    end

    context "with a backslash and a question mark in the filter keys" do
      let(:region) { create(:billable_metric_filter, billable_metric:, key: "region\\", values: ["us\\", "eu", "apac"]) }
      let(:model) { create(:billable_metric_filter, billable_metric:, key: "model?", values: %w[a b c]) }
      let(:filter_values) { super().merge(us: {region => ["us\\"]}, us_a: {region => ["us\\"], model => %w[a]}) }
      let(:events) do
        super().map do |properties, value|
          properties = properties.transform_keys("region" => "region\\", "model" => "model?")
          properties["region\\"] = "us\\" if properties["region\\"] == "us"
          [properties, value]
        end
      end

      it_behaves_like "the filter stores"

      it "counts an event in the one filter it is billed on" do
        totals = pricing_buckets.to_h { [it.charge_filter.id, scanned_store(it).sum.value] }

        expect(totals.values).to match_array([4, 3, 32, 72, 144 + 256])
      end
    end

    context "with a duplicated event" do
      before do
        Clickhouse::EventsEnriched.create!(
          transaction_id: "tr_0",
          organization_id: organization.id,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: boundaries[:from_datetime],
          properties: {"region" => "eu", "model" => "a", "value" => "1"},
          value: "1",
          decimal_value: 1,
          enriched_at: Time.current + 1.second
        )
      end

      it_behaves_like "the filter stores"
    end

    context "with pricing group keys" do
      let(:charge_properties) { {"amount" => "1", "pricing_group_keys" => ["user"]} }
      let(:filter_properties) { {us_a: {"pricing_group_keys" => %w[user model]}, b: {"pricing_group_keys" => []}} }
      let(:watermark) { (Time.current + 1.minute).floor(3) }

      it_behaves_like "the filter stores"

      it "groups every filter by its own keys as its own store does" do
        pricing_buckets.reject { filter_store(it).grouped_by.blank? }.each do |item|
          store = filter_store(item)

          expect(sorted(scanned_store(item).grouped_sum)).to eq(sorted(store.grouped_sum))
          expect(sorted(scanned_store(item).grouped_count)).to eq(sorted(store.grouped_count))
        end
      end

      context "with an event ingested after the watermark of a recurring sum" do
        before do
          Clickhouse::EventsEnriched.create!(
            transaction_id: "tr_late",
            organization_id: organization.id,
            external_subscription_id: subscription.external_id,
            code: billable_metric.code,
            timestamp: boundaries[:from_datetime] - 10.days,
            properties: {"region" => "us", "user" => "u1", "value" => "512"},
            value: "512",
            decimal_value: 512,
            enriched_at: watermark + 1.minute
          )
        end

        it "answers every filter as its own store does" do
          pricing_buckets.each do |item|
            scanned = scanned_store(item).tap { it.use_from_boundary = false }
            store = filter_store(item).tap { it.use_from_boundary = false }

            expect(scanned.recurring_sum(watermark:)).to eq(store.recurring_sum(watermark:))
            next if store.grouped_by.blank?

            expect(sorted(scanned.grouped_recurring_sum(watermark:))).to eq(sorted(store.grouped_recurring_sum(watermark:)))
          end
        end
      end
    end

    context "when a filter is ignored in a part of the window only" do
      let(:pricing_buckets) { [*super()[...-1], default_bucket] }
      let(:default_bucket) do
        bucket = Fees::ChargeService::Sources::Charge.new(charge: loaded_charge, boundaries: nil).pricing_buckets.last
        filters = bucket.matching_and_ignored_filters

        instance_double(
          bucket.class,
          charge_filter: bucket.charge_filter,
          pricing_group_keys: bucket.pricing_group_keys,
          matching_and_ignored_filters: instance_double(filters.class, matching_filters: {}, ignored_filters: [ignored_filter])
        )
      end

      # The eu events are sent at hours 4, 5 and 6: the first one is outside of the window.
      let(:ignored_filter) do
        Events::BillingPeriodFilters::IgnoredFilter.within(
          {"region" => ["eu"]},
          [[boundaries[:from_datetime] + 5.hours, boundaries[:from_datetime] + 7.hours]]
        )
      end

      before do
        source = instance_double(Fees::ChargeService::Sources::Charge, pricing_buckets:)
        allow(Fees::ChargeService::Sources::Charge).to receive(:new).and_return(source)
      end

      it_behaves_like "the filter stores"

      it "attributes every event" do
        record_queries { expect(scanned_store(default_bucket).sum.value).to eq(511 - 32 - 64) }

        expect(queries.grep(/ARRAY JOIN/).sole).not_to include("GROUP BY p_0")
      end
    end

    context "with several batches of filters" do
      before do
        stub_const("#{described_class}::FILTERS_PER_PREGROUPED_SCAN", 2)
        allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_call_original
      end

      it_behaves_like "the filter stores"

      it "reads the events once per batch" do
        pricing_buckets.each { scanned_store(it).sum }

        expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).exactly(3).times
      end
    end

    context "with a max charge" do
      let(:billable_metric) { create(:max_billable_metric, organization:, field_name: "value") }

      it "attributes every event" do
        record_queries do
          pricing_buckets.each { expect(scanned_store(it).max).to eq(filter_store(it).max) }
        end

        expect(queries.grep(/ARRAY JOIN/).sole).not_to include("GROUP BY p_0")
      end
    end
  end

  describe "a sum above the limit of Decimal(38, 26)" do
    let(:charge_properties) { {"amount" => "1", "pricing_group_keys" => ["user"]} }
    let(:events) { Array.new(250) { [{"region" => "us", "user" => "u1"}, 8_000_000_000] } }
    let(:item) { pricing_buckets.find { it.charge_filter.persisted? && it.charge_filter.to_h == {"region" => ["us"]} } }
    let(:total) { BigDecimal("2000000000000") } # 250 x 8e9, above the 1.70e12 a Decimal(38, 26) sum holds

    it "sums the events of the filter exactly" do
      expect(scanned_store(item).sum.to_h).to eq(value: total, events_count: 250)
      expect(scanned_store(item).grouped_sum.map(&:to_h)).to eq([{groups: {"user" => "u1"}, value: total, events_count: 250}])
    end

    it "keeps the exact sum in the value and the snapshot value of a recurring sum" do
      store = scanned_store(item).tap { it.use_from_boundary = false }
      watermark = (Time.current + 1.minute).floor(3)

      expect(store.recurring_sum(watermark:).to_h).to eq(value: total, snapshot_value: total, events_count: 250, snapshot_events_count: 250)
    end
  end

  describe "the late events" do
    let(:watermark) { (Time.current + 1.minute).floor(3) }
    let(:period) do
      RecurringAggregationSnapshots::FetchService::Period.new(to_datetime: boundaries[:from_datetime] + 5.hours, watermark:)
    end

    def late_event(transaction_id:, timestamp:, properties:)
      Clickhouse::EventsEnriched.create!(
        transaction_id:,
        organization_id: organization.id,
        external_subscription_id: subscription.external_id,
        code: billable_metric.code,
        timestamp:,
        properties: properties.merge("value" => "1"),
        value: "1",
        decimal_value: 1,
        enriched_at: watermark + 1.minute
      )
    end

    def raw_event(transaction_id:, timestamp:, ingested_at:)
      Clickhouse::EventsRaw.create!(
        organization_id: organization.id,
        external_customer_id: customer.external_id,
        external_subscription_id: subscription.external_id,
        transaction_id:,
        timestamp:,
        code: billable_metric.code,
        properties: {},
        ingested_at:
      )
    end

    it "finds none" do
      pricing_buckets.each do |item|
        expect(scan.late_ingestion?(filter_store(item), period)).to be(false)
        expect(scan.resent_after_watermark?(filter_store(item), period)).to be(false)
      end
    end

    context "with an event dated in the period and ingested after its watermark" do
      before do
        late_event(transaction_id: "tr_late", timestamp: boundaries[:from_datetime] - 10.days, properties: {"region" => "us"})
        raw_event(transaction_id: "tr_late", timestamp: boundaries[:from_datetime] - 10.days, ingested_at: watermark + 1.minute)
      end

      it "finds it in the filters whose store does, and no re-send" do
        late = pricing_buckets.map { scan.late_ingestion?(filter_store(it), period) }

        expect(late).to eq(pricing_buckets.map { filter_store(it).late_ingestion?(period) })
        expect(late).to include(true, false)
        expect(pricing_buckets.map { scan.resent_after_watermark?(filter_store(it), period) }).to all(be(false))
      end

      context "when asked for every filter of the charge" do
        let(:stores) { pricing_buckets.map { filter_store(it) } }
        let(:resent_lookups) { [] }

        before do
          allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_call_original
          stores.each do |store|
            allow(store).to receive(:resent_after_watermark_sql).and_wrap_original do |original, *args|
              resent_lookups << store
              original.call(*args)
            end
          end
        end

        def ask_every_filter
          stores.each do |store|
            scan.late_ingestion?(store, period)
            scan.resent_after_watermark?(store, period)
          end
        end

        it "reads the late events once" do
          ask_every_filter

          expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).once
        end

        context "with several batches of filters" do
          before { stub_const("#{described_class}::FILTERS_PER_SCAN", 2) }

          it "reads the late events once per batch, and looks for a re-send in the first one only" do
            ask_every_filter

            expect(Events::Stores::Utils::ClickhouseConnection).to have_received(:connection_with_retry).exactly(3).times
            expect(resent_lookups.size).to eq(1)
          end
        end
      end
    end

    # tr_0 is dated at the start of the period, in us, and re-sent in eu
    context "with a re-send of an event ingested by the watermark" do
      before do
        raw_event(transaction_id: "tr_0", timestamp: boundaries[:from_datetime], ingested_at: watermark - 1.minute)
        raw_event(transaction_id: "tr_0", timestamp: boundaries[:from_datetime], ingested_at: watermark + 1.minute)
        late_event(transaction_id: "tr_0", timestamp: boundaries[:from_datetime], properties: {"region" => "eu", "model" => "a"})
      end

      it "finds it for every filter, as the filter stores do" do
        expect(pricing_buckets.map { scan.resent_after_watermark?(filter_store(it), period) }).to all(be(true))
        expect(pricing_buckets.map { filter_store(it).resent_after_watermark?(period) }).to all(be(true))
      end

      context "with several batches of filters" do
        before { stub_const("#{described_class}::FILTERS_PER_SCAN", 2) }

        it "finds it for the filters of every batch" do
          expect(pricing_buckets.reverse.map { scan.resent_after_watermark?(filter_store(it), period) }).to all(be(true))
        end
      end
    end

    describe "#covers_late_events?" do
      it "covers the stores of the charge's filters, whatever their groups" do
        expect(pricing_buckets.map { scan.covers_late_events?(filter_store(it).tap { it.grouped_by = ["workspace"] }) })
          .to all(be(true))
      end

      context "when the caller narrowed the store's conditions" do
        it "does not cover the store" do
          store = Events::Stores::ClickhouseStore.new(
            code: billable_metric.code,
            billing_context:,
            boundaries:,
            filters: filter_store(pricing_buckets.first).filters.merge(matching_filters: {"region" => ["eu"]})
          )

          expect(scan.covers_late_events?(store)).to be(false)
        end
      end
    end
  end

  describe "a max charge" do
    let(:billable_metric) { create(:max_billable_metric, organization:, field_name: "value") }
    let(:charge_properties) { {"amount" => "1", "pricing_group_keys" => ["user"]} }
    # The most recent events are the smallest, so the max of a filter is not its latest value.
    let(:events) { super().reverse }

    it "answers every filter as its own store does" do
      pricing_buckets.each do |item|
        expect(scanned_store(item).max).to eq(filter_store(item).max)
        expect(scanned_store(item).max(with_count: false)).to eq(filter_store(item).max(with_count: false))
        expect(scanned_store(item).count).to eq(filter_store(item).count)
        expect(sorted(scanned_store(item).grouped_max)).to eq(sorted(filter_store(item).grouped_max))
      end
    end

    it "leaves the other aggregations to the filter stores" do
      expect(pricing_buckets.map { scan.covers?(filter_store(it), :sum) }).to all(be(false))
      expect(pricing_buckets.map { scan.covers?(filter_store(it), :last) }).to all(be(false))
    end
  end

  describe "a latest charge" do
    let(:billable_metric) { create(:latest_billable_metric, organization:, field_name: "value") }
    let(:charge_properties) { {"amount" => "1", "pricing_group_keys" => ["user"]} }
    # The most recent events are the smallest, so the latest value of a filter is not its max.
    let(:events) { super().reverse }

    shared_examples "the filter stores of a latest charge" do
      it "answers every filter as its own store does" do
        pricing_buckets.each do |item|
          expect(scanned_store(item).last).to eq(filter_store(item).last)
          expect(scanned_store(item).last(with_count: false)).to eq(filter_store(item).last(with_count: false))
          expect(scanned_store(item).count).to eq(filter_store(item).count)
          expect(sorted(scanned_store(item).grouped_last)).to eq(sorted(filter_store(item).grouped_last))
        end
      end
    end

    it_behaves_like "the filter stores of a latest charge"

    it "answers the value of the latest event of each filter" do
      totals = pricing_buckets.to_h { [it.charge_filter.id, scanned_store(it).last.value] }

      expect(totals.values).to match_array([1, 4, 32, 8, 16])
    end

    context "when the latest event of a filter has no value" do
      before do
        Clickhouse::EventsEnriched.create!(
          transaction_id: "tr_without_value",
          organization_id: organization.id,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: boundaries[:from_datetime] + 1.day,
          properties: {"region" => "eu", "model" => "b", "user" => "u2"},
          value: nil,
          decimal_value: nil,
          enriched_at: Time.current
        )
      end

      it_behaves_like "the filter stores of a latest charge"

      it "answers no value for it" do
        item = pricing_buckets.find { it.charge_filter.persisted? && it.charge_filter.to_h == {"model" => ["b"]} }

        expect(scanned_store(item).last.value).to be_nil
      end
    end
  end

  describe "#covers?" do
    let(:item) { pricing_buckets.first }

    it "covers the stores of the charge's filters" do
      expect(pricing_buckets.map { scan.covers?(filter_store(it)) }).to all(be(true))
    end

    context "when the caller narrowed the store's conditions" do
      it "does not cover the store" do
        store = Events::Stores::ClickhouseStore.new(
          code: billable_metric.code,
          billing_context:,
          boundaries:,
          filters: filter_store(item).filters.merge(matching_filters: {"region" => ["eu"]})
        )

        expect(scan.covers?(store)).to be(false)
      end
    end

    context "when the store groups by a key no filter prices by" do
      it "does not cover the store" do
        store = filter_store(item).tap { it.grouped_by = ["workspace"] }

        expect(scan.covers?(store)).to be(false)
      end
    end
  end

  describe "ChargeFiltersScanStore#incremental_sum?" do
    it "is false without the incremental cache" do
      expect(pricing_buckets.map { scanned_store(it).incremental_sum? }).to all(be(false))
    end

    context "with the incremental cache" do
      subject(:scan) do
        described_class.new(
          charge: loaded_charge,
          incremental: Events::Stores::ChargeFiltersScan::IncrementalCache.new(subscription:, charge: loaded_charge)
        )
      end

      it "is true for the stores the scan covers" do
        expect(pricing_buckets.map { scanned_store(it).incremental_sum? }).to all(be(true))
      end

      it "is false for a store narrowed to one group" do
        store = scanned_store(pricing_buckets.first)

        store.with_grouped_by_values({"region" => "us"}) do
          expect(store.incremental_sum?).to be(false)
        end
      end
    end
  end

  describe ".supported_charge?" do
    it "supports a sum charge with filters" do
      expect(described_class.supported_charge?(charge)).to be(true)
    end

    context "with a charge without filters" do
      let(:filter_values) { {} }

      it "does not support it" do
        expect(described_class.supported_charge?(loaded_charge)).to be(false)
      end
    end

    context "with a prorated charge" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "value", recurring: true) }
      let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:, prorated: true, properties: charge_properties) }

      it "does not support it" do
        expect(described_class.supported_charge?(charge)).to be(false)
      end
    end

    context "with a unique count metric" do
      let(:billable_metric) { create(:unique_count_billable_metric, organization:, field_name: "value") }

      it "does not support it" do
        expect(described_class.supported_charge?(charge)).to be(false)
      end
    end

    context "with a max metric" do
      let(:billable_metric) { create(:max_billable_metric, organization:, field_name: "value") }

      it "only supports it with the incremental cache" do
        expect(described_class.supported_charge?(charge)).to be(false)
        expect(described_class.supported_charge?(charge, incremental: true)).to be(true)
      end
    end

    context "with a latest metric" do
      let(:billable_metric) { create(:latest_billable_metric, organization:, field_name: "value") }

      it "only supports it with the incremental cache" do
        expect(described_class.supported_charge?(charge)).to be(false)
        expect(described_class.supported_charge?(charge, incremental: true)).to be(true)
      end
    end
  end
end
