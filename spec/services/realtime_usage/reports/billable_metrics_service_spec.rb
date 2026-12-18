# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::Reports::BillableMetricsService, clickhouse: {clean_before: true}, transaction: false do
  subject(:result) do
    described_class.call(organization:, billable_metrics:, dimension_keys:, from_datetime:, to_datetime:)
  end

  let(:organization) { create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage"]) }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "value") }
  let(:billable_metrics) { [billable_metric] }
  let(:dimension_keys) { nil }
  let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us asia]) }

  let(:plan) { create(:plan, organization:) }
  let(:charge) { create(:standard_charge, plan:, billable_metric:) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, customer:, plan:) }

  let(:other_plan) { create(:plan, organization:) }
  let(:other_charge) { create(:standard_charge, plan: other_plan, billable_metric:) }
  let(:other_subscription) { create(:subscription, customer:, plan: other_plan) }

  let(:from_datetime) { Time.zone.parse("2026-08-24 09:20:00") }
  let(:to_datetime) { Time.zone.parse("2026-08-24 11:05:00") }

  include_context "with realtime usage availability"

  def region_filter(charge, value)
    create(:charge_filter, charge:).tap do |charge_filter|
      create(:charge_filter_value, charge_filter:, billable_metric_filter: region, values: [value])
    end
  end

  def insert_bucket(bucket:, units:, charge: self.charge, subscription: self.subscription, charge_filter: nil, grouped_by: "{}", billable_metric: self.billable_metric, last_event_at: nil, plan_id: subscription.plan_id)
    create(
      :clickhouse_usage_bucket,
      subscription:,
      customer:,
      organization:,
      billable_metric:,
      charge:,
      plan_id:,
      bucket: Time.zone.parse("2026-08-24 #{bucket}"),
      charge_filter_id: charge_filter&.id || "",
      grouped_by:,
      units:,
      last_event_at: last_event_at || Time.zone.parse("2026-08-24 #{bucket}")
    )
  end

  context "with filters on the same values in two plans" do
    before do
      insert_bucket(bucket: "09:30", units: 10, charge_filter: region_filter(charge, "eu"))
      insert_bucket(bucket: "10:15", units: 5, charge: other_charge, subscription: other_subscription, charge_filter: region_filter(other_charge, "eu"))
      insert_bucket(bucket: "10:30", units: 7, charge_filter: region_filter(charge, "us"))
      insert_bucket(bucket: "10:45", units: 1)
    end

    it "merges them into one dimension, biggest first" do
      report = result.billable_metrics.sole

      expect(report.billable_metric).to eq(billable_metric)
      expect(report.units).to eq(23)
      expect(report.time_granularity).to eq("hour")
      expect(report.dimensions.map { |dimension| [dimension.name, dimension.values, dimension.units.to_f, dimension.other] }).to eq(
        [["eu", {"region" => ["eu"]}, 15.0, false], ["us", {"region" => ["us"]}, 7.0, false], [nil, {}, 1.0, false]]
      )
    end

    it "breaks every period down by dimension" do
      report = result.billable_metrics.sole

      expect(report.points.map(&:time)).to eq([Time.zone.parse("2026-08-24 09:00"), Time.zone.parse("2026-08-24 10:00"), Time.zone.parse("2026-08-24 11:00")])
      expect(report.points.map { |point| point.units.to_f }).to eq([10.0, 13.0, 0.0])
      expect(report.points.map { |point| point.breakdown.map { |usage| usage.units.to_f } }).to eq([[10.0, 0.0, 0.0], [5.0, 7.0, 1.0], [0.0, 0.0, 0.0]])
      expect(report.points.first.breakdown.map(&:dimension_key)).to eq(report.dimensions.map(&:key))
    end

    context "with dimension keys" do
      let(:dimension_keys) do
        described_class.call(organization:, billable_metrics:, from_datetime:, to_datetime:)
          .billable_metrics.sole.dimensions.select { |dimension| dimension.name == "us" }.map(&:key)
      end

      it "only reports them" do
        report = result.billable_metrics.sole

        expect(report.units).to eq(7)
        expect(report.dimensions.map(&:name)).to eq(["us"])
      end
    end
  end

  context "with pricing group keys" do
    before do
      insert_bucket(bucket: "09:30", units: 3, grouped_by: %({"gpu":"a100"}))
      insert_bucket(bucket: "09:45", units: 4, grouped_by: %({"gpu":"h100"}))
    end

    it "splits on their values" do
      expect(result.billable_metrics.sole.dimensions.map { |dimension| [dimension.name, dimension.values] }).to eq(
        [["h100", {"gpu" => ["h100"]}], ["a100", {"gpu" => ["a100"]}]]
      )
    end
  end

  context "with more dimensions than the served series" do
    before do
      stub_const("#{described_class}::MAX_DIMENSIONS", 1)

      insert_bucket(bucket: "09:30", units: 10, charge_filter: region_filter(charge, "eu"))
      insert_bucket(bucket: "09:30", units: 4, charge_filter: region_filter(charge, "us"))
      insert_bucket(bucket: "10:30", units: 2, charge_filter: region_filter(charge, "asia"))
    end

    it "folds the tail into one series that keeps every period summing to its total" do
      report = result.billable_metrics.sole

      expect(report.dimensions.map { |dimension| [dimension.name, dimension.units.to_f, dimension.other] }).to eq(
        [["eu", 10.0, false], [nil, 6.0, true]]
      )
      expect(report.points.map { |point| point.breakdown.map { |usage| usage.units.to_f } }).to eq([[10.0, 4.0], [0.0, 2.0], [0.0, 0.0]])
      expect(report.points.first.breakdown.map(&:dimension_key)).to eq(["{\"region\":[\"eu\"]}\u001F", described_class::OTHER_KEY])
    end

    context "with another metric that does not fold" do
      let(:count_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }
      let(:count_charge) { create(:standard_charge, plan:, billable_metric: count_metric) }
      let(:billable_metrics) { [billable_metric, count_metric] }

      before { insert_bucket(bucket: "09:30", units: 3, billable_metric: count_metric, charge: count_charge) }

      it "keeps its dimension as its own series" do
        count_report = result.billable_metrics.last

        expect(result.billable_metrics.first.dimensions.map(&:other)).to eq([false, true])
        expect(count_report.dimensions.map { |dimension| [dimension.key, dimension.units.to_f, dimension.other] }).to eq(
          [[RealtimeUsage::Reports::DimensionKey::SEPARATOR, 3.0, false]]
        )
        expect(count_report.points.map { |point| point.breakdown.map { |usage| usage.units.to_f } }).to eq([[3.0], [0.0], [0.0]])
      end
    end

    context "with a max metric" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "max_agg", field_name: "value") }

      before do
        insert_bucket(bucket: "09:45", units: 1, charge_filter: region_filter(charge, "us"))
        insert_bucket(bucket: "10:30", units: 3, charge: other_charge, subscription: other_subscription, charge_filter: region_filter(other_charge, "us"))
      end

      it "folds the sum of the real maxes of the tail" do
        report = result.billable_metrics.sole

        expect(report.dimensions.map { |dimension| [dimension.name, dimension.units.to_f, dimension.other] }).to eq(
          [["eu", 10.0, false], [nil, 9.0, true]]
        )
        expect(report.points.map { |point| point.breakdown.map { |usage| usage.units.to_f } }).to eq([[10.0, 4.0], [0.0, 5.0], [0.0, 0.0]])
      end
    end
  end

  context "with several metrics" do
    let(:count_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }
    let(:unique_metric) { create(:billable_metric, organization:, aggregation_type: "unique_count_agg", field_name: "value") }
    let(:billable_metrics) { [billable_metric, count_metric, unique_metric] }

    before do
      insert_bucket(bucket: "09:30", units: 10)
      insert_bucket(bucket: "09:30", units: 3, billable_metric: count_metric, charge: create(:standard_charge, plan:, billable_metric: count_metric))
    end

    it "answers every metric the buckets serve, in order, and leaves the others out" do
      expect(result.billable_metrics.map { |report| [report.billable_metric, report.units.to_f] }).to eq(
        [[billable_metric, 10.0], [count_metric, 3.0]]
      )
    end
  end

  context "with sum, max and latest metrics read together" do
    let(:max_metric) { create(:billable_metric, organization:, aggregation_type: "max_agg", field_name: "value") }
    let(:latest_metric) { create(:billable_metric, organization:, aggregation_type: "latest_agg", field_name: "value") }
    let(:max_charge) { create(:standard_charge, plan:, billable_metric: max_metric) }
    let(:latest_charge) { create(:standard_charge, plan:, billable_metric: latest_metric) }
    let(:billable_metrics) { [billable_metric, max_metric, latest_metric] }

    before do
      [[billable_metric, charge], [max_metric, max_charge], [latest_metric, latest_charge]].each do |metric, metric_charge|
        insert_bucket(bucket: "09:30", units: 4, billable_metric: metric, charge: metric_charge)
        insert_bucket(bucket: "09:45", units: 2, billable_metric: metric, charge: metric_charge)
        insert_bucket(bucket: "10:15", units: 3, billable_metric: metric, charge: metric_charge)
      end
    end

    it "aggregates each one as its metric does" do
      expect(result.billable_metrics.map { |report| [report.units.to_f, report.points.map { |point| point.units.to_f }] }).to eq(
        [[9.0, [6.0, 3.0, 0.0]], [4.0, [4.0, 3.0, 0.0]], [3.0, [2.0, 3.0, 0.0]]]
      )
    end
  end

  context "with a plan charging the metric twice" do
    let(:second_charge) { create(:standard_charge, plan:, billable_metric:) }

    before do
      insert_bucket(bucket: "09:30", units: 10)
      insert_bucket(bucket: "09:30", units: 10, charge: second_charge)
    end

    it "counts the usage once" do
      expect(result.billable_metrics.sole.units).to eq(10)
      expect(result.billable_metrics.sole.points.first.units).to eq(10)
    end
  end

  context "with charges of one metric splitting the usage differently" do
    let(:second_charge) { create(:standard_charge, plan:, billable_metric:) }

    before do
      insert_bucket(bucket: "09:30", units: 6, charge_filter: region_filter(charge, "eu"))
      insert_bucket(bucket: "09:30", units: 4)
      insert_bucket(bucket: "09:30", units: 10, charge: second_charge)
    end

    it "reads the charge splitting it the finest, once" do
      report = result.billable_metrics.sole

      expect(report.units).to eq(10)
      expect(report.dimensions.map { |dimension| [dimension.name, dimension.units.to_f] }).to eq([["eu", 6.0], [nil, 4.0]])
      expect(report.points.first.units).to eq(10)
    end

    context "with dimension keys" do
      let(:dimension_keys) { [RealtimeUsage::Reports::DimensionKey::SEPARATOR] }

      it "filters the usage of the charge read" do
        expect(result.billable_metrics.sole.units).to eq(4)
      end
    end
  end

  context "with a subscription whose charge changes in the window" do
    let(:override_charge) { create(:standard_charge, plan: create(:plan, organization:), billable_metric:) }

    before do
      insert_bucket(bucket: "09:30", units: 10, charge_filter: region_filter(charge, "eu"))
      insert_bucket(bucket: "10:30", units: 5, charge: override_charge, plan_id: override_charge.plan_id)
    end

    it "keeps the usage read by both charges" do
      report = result.billable_metrics.sole

      expect(report.units).to eq(15)
      expect(report.points.map { |point| point.units.to_f }).to eq([10.0, 5.0, 0.0])
    end
  end

  context "with the folded series as a dimension key" do
    let(:dimension_keys) { [described_class::OTHER_KEY] }

    it "fails with a validation error" do
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq({dimension_keys: ["invalid_dimension_key"]})
    end
  end

  context "with a recurring metric" do
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "value", recurring: true) }

    it "leaves it out" do
      expect(result.billable_metrics).to eq([])
    end
  end

  context "with a max metric" do
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "max_agg", field_name: "value") }

    before do
      insert_bucket(bucket: "09:30", units: 4)
      insert_bucket(bucket: "09:45", units: 9)
      insert_bucket(bucket: "10:15", units: 6)
      insert_bucket(bucket: "10:30", units: 5, charge: other_charge, subscription: other_subscription)
    end

    it "reads every subscription on its max and adds the subscriptions up" do
      report = result.billable_metrics.sole

      expect(report.points.map { |point| point.units.to_f }).to eq([9.0, 11.0, 0.0])
      expect(report.units).to eq(14)
    end
  end

  context "with a latest metric" do
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "latest_agg", field_name: "value") }

    before do
      insert_bucket(bucket: "09:30", units: 4)
      insert_bucket(bucket: "09:45", units: 2, last_event_at: Time.zone.parse("2026-08-24 09:50"))
      insert_bucket(bucket: "10:15", units: 7)
      insert_bucket(bucket: "10:30", units: 5, charge: other_charge, subscription: other_subscription)
    end

    it "reads every subscription on its latest value and adds the subscriptions up" do
      report = result.billable_metrics.sole

      expect(report.points.map { |point| point.units.to_f }).to eq([2.0, 12.0, 0.0])
      expect(report.units).to eq(12)
    end
  end

  context "without usage" do
    it "reports empty periods" do
      report = result.billable_metrics.sole

      expect(report.units).to eq(0)
      expect(report.dimensions).to eq([])
      expect(report.points.map { |point| [point.units.to_f, point.breakdown] }).to eq([[0.0, []], [0.0, []], [0.0, []]])
    end
  end

  context "with the external id of a contract" do
    subject(:result) do
      described_class.call(organization:, billable_metrics:, from_datetime:, to_datetime:, external_contract_id: "contract")
    end

    it "fails with a validation error, as the organization is not on the product pipeline" do
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq({external_contract_id: ["not_on_pipeline"]})
    end
  end

  context "with an organization on the product pipeline" do
    subject(:result) do
      described_class.call(organization:, billable_metrics:, dimension_keys:, from_datetime:, to_datetime:, external_subscription_id:)
    end

    let(:organization) do
      create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage", "product_catalog"])
    end
    let(:external_subscription_id) { nil }
    let(:product) { create(:product, organization:, billable_metric:) }
    let(:contract) { create(:contract, customer:, organization:) }
    let(:other_contract) { create(:contract, customer:, organization:) }
    let(:tier) { create(:billable_metric_filter, billable_metric:, key: "tier", values: %w[gold silver]) }
    let(:region_eu) { product_filter(product, region => "eu") }
    let(:region_eu_gold) { product_filter(product, region => "eu", tier => "gold") }

    before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw" }

    after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

    def product_filter(product, values)
      create(:product_filter, organization:, product:).tap do |filter|
        values.each do |metric_filter, value|
          create(:product_filter_value, organization:, product_filter: filter, billable_metric_filter: metric_filter, value:)
        end
      end
    end

    def insert_product_bucket(bucket:, units:, product: self.product, contract: self.contract, product_filters: [])
      create(
        :clickhouse_product_usage_bucket,
        contract:,
        organization:,
        product:,
        product_filters:,
        bucket: Time.zone.parse("2026-08-24 #{bucket}"),
        aggregation_type: "sum",
        units:,
        last_event_at: Time.zone.parse("2026-08-24 #{bucket}")
      )
    end

    context "with events matching several filters" do
      before do
        insert_product_bucket(bucket: "09:30", units: 10, product_filters: [region_eu, region_eu_gold])
        insert_product_bucket(bucket: "10:15", units: 5, contract: other_contract, product_filters: [region_eu])
        insert_product_bucket(bucket: "10:30", units: 2)
      end

      it "counts each event once, under the winning filter" do
        report = result.billable_metrics.sole

        expect(report.units).to eq(17) # 10 + 5 + 2, each row once
        expect(report.dimensions.map { |dimension| [dimension.name, dimension.values, dimension.units.to_f] }).to eq(
          [["eu, gold", {"region" => ["eu"], "tier" => ["gold"]}, 10.0], ["eu", {"region" => ["eu"]}, 5.0], [nil, {}, 2.0]]
        )
        expect(report.points.map { |point| point.units.to_f }).to eq([10.0, 7.0, 0.0]) # 09:00: 10; 10:00: 5 + 2; 11:00: none
      end

      context "with dimension keys" do
        let(:dimension_keys) { [RealtimeUsage::Reports::DimensionKey::SEPARATOR] }

        it "filters the rows matching no filter" do
          expect(result.billable_metrics.sole.units).to eq(2)
        end
      end
    end

    context "with a metric on two products of a contract" do
      let(:second_product) { create(:product, organization:, billable_metric:) }

      before do
        insert_product_bucket(bucket: "09:30", units: 6, product_filters: [region_eu])
        insert_product_bucket(bucket: "09:30", units: 4)
        insert_product_bucket(bucket: "09:30", units: 10, product: second_product)
        insert_product_bucket(bucket: "10:30", units: 3, product: second_product)
      end

      it "reads one product per bucket, the one splitting the usage the finest" do
        report = result.billable_metrics.sole

        expect(report.units).to eq(13) # 6 + 4 from the filtered product at 09:30, 3 from the other at 10:30
        # 7: 4 unfiltered at 09:30 + 3 from second_product at 10:30
        expect(report.dimensions.map { |dimension| [dimension.name, dimension.units.to_f] }).to eq([[nil, 7.0], ["eu", 6.0]])
        expect(report.points.map { |point| point.units.to_f }).to eq([10.0, 3.0, 0.0]) # 09:00: 6 + 4; 10:00: 3; 11:00: none
      end
    end

    context "with a max metric on two products tied in a bucket" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "max_agg", field_name: "value") }
      let(:us) { product_filter(product, region => "us") }
      let(:product) { create(:product, id: "ffffffff-ffff-4fff-bfff-ffffffffffff", organization:, billable_metric:) }
      let(:unfiltered_product) { create(:product, id: "00000000-0000-4000-8000-000000000001", organization:, billable_metric:) }

      before do
        insert_product_bucket(bucket: "09:30", units: 10, product_filters: [region_eu])
        insert_product_bucket(bucket: "09:30", units: 10, product: unfiltered_product)
        insert_product_bucket(bucket: "10:00", units: 3, product_filters: [region_eu])
        insert_product_bucket(bucket: "10:00", units: 5, product_filters: [us])
        insert_product_bucket(bucket: "10:00", units: 5, product: unfiltered_product)
      end

      it "reads the product ranked on the whole window in every bucket" do
        report = result.billable_metrics.sole

        expect(report.units).to eq(15) # eu max 10 + us max 5, all read on the filtered product
        expect(report.dimensions.map { |dimension| [dimension.name, dimension.units.to_f] }).to eq([["eu", 10.0], ["us", 5.0]])
      end
    end

    context "with a max metric on a filtered and an unfiltered product of a contract" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "max_agg", field_name: "value") }
      let(:products) { create_list(:product, 2, organization:, billable_metric:).sort_by(&:id) }
      let(:unfiltered) { products.first }
      let(:filtered) { products.last }

      before do
        filtered_eu = product_filter(filtered, region => "eu")
        filtered_us = product_filter(filtered, region => "us")
        # 09:30: each product counts one dimension, so a per-bucket rank picks the smaller id
        insert_product_bucket(bucket: "09:30", units: 10, product: filtered, product_filters: [filtered_eu])
        insert_product_bucket(bucket: "09:30", units: 10, product: unfiltered)
        insert_product_bucket(bucket: "10:30", units: 4, product: filtered, product_filters: [filtered_eu])
        insert_product_bucket(bucket: "10:30", units: 6, product: filtered, product_filters: [filtered_us])
        insert_product_bucket(bucket: "10:30", units: 6, product: unfiltered)
      end

      it "shows the max of one product over the window" do
        expect(result.billable_metrics.sole.units).to eq(16) # filtered product: max(eu) 10 + max(us) 6
      end
    end

    context "with a max metric on two contracts" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "max_agg", field_name: "value") }

      before do
        insert_product_bucket(bucket: "09:30", units: 5)
        insert_product_bucket(bucket: "10:30", units: 3, contract: other_contract)
      end

      it "adds the max of each contract" do
        expect(result.billable_metrics.sole.units).to eq(8) # max of contract 5 + max of other_contract 3
      end
    end

    context "with the external id of a subscription" do
      let(:external_subscription_id) { subscription.external_id }

      it "fails with a validation error" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq({external_subscription_id: ["not_on_pipeline"]})
      end
    end

    context "with a blank external subscription id" do
      let(:external_subscription_id) { "" }

      it "ignores it" do
        expect(result).to be_success
      end
    end
  end

  context "when real-time usage is not enabled for the organization" do
    let(:organization) { create(:organization, clickhouse_events_store: true) }

    it "fails with a forbidden error" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
    end
  end
end
