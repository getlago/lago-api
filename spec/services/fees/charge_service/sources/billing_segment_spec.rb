# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::ChargeService::Sources::BillingSegment do
  subject(:source) { described_class.new(billing_segment:) }

  let(:organization) { create(:organization) }
  let(:billable_metric) do
    build(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "amount", recurring: true)
  end
  let(:product) { build(:product, organization:, billable_metric:) }
  let(:rate_card) { build(:rate_card, organization:, product:, currency: "USD", proration: true) }
  let(:contract_rate_card) { build(:contract_rate_card, organization:, rate_card:) }
  let(:rate_properties) { {"amount" => "30"} }
  let(:segment_rate_properties) do
    {"amount" => "20", "free_units_per_events" => "2", "free_units_per_total_aggregation" => "3"}
  end
  let(:rate_card_rate) do
    build(:rate_card_rate, organization:, rate_card:, rate_model: "standard", rate_properties:)
  end
  let(:pricing_unit) { nil }
  let(:billing_segment) do
    build(
      :billing_segment,
      organization:,
      contract: contract_rate_card.contract,
      customer: contract_rate_card.contract.customer,
      contract_rate_card:,
      rate_card_rate:,
      pricing_unit:,
      currency: "USD",
      rate_properties: segment_rate_properties,
      proration_ratio: 0.5,
      billing_at: Time.zone.parse("2026-10-01"),
      cycle_started_at: Time.zone.parse("2026-09-01"),
      started_at: Time.zone.parse("2026-09-01"),
      ended_at: BillingSegment.inclusive_end(Time.zone.parse("2026-10-01"))
    )
  end

  describe "#charge_id" do
    it "returns nil for a catalog product without a legacy charge" do
      expect(source.charge_id).to be_nil
    end

    context "with a legacy charge" do
      let(:charge) { build_stubbed(:standard_charge) }
      let(:product) { build(:product, organization:, billable_metric:, charge:) }

      it "returns the linked charge ID" do
        expect(source.charge_id).to eq(charge.id)
      end
    end
  end

  describe "#boundaries" do
    subject(:boundaries) { source.boundaries }

    let(:billable_metric) do
      build(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "amount", recurring: false)
    end
    let(:rate_model) { "standard" }
    let(:rate_card_rate) do
      build(:rate_card_rate, organization:, rate_card:, rate_model:, rate_properties: {"amount" => "2"})
    end
    let(:rate_override) { nil }
    let(:billing_segment) do
      build(
        :billing_segment,
        organization:,
        contract_rate_card:,
        rate_card_rate:,
        rate_override:,
        cycle_started_at: Time.zone.parse("2027-01-01"),
        started_at: Time.zone.parse("2027-01-15"),
        ended_at: Time.zone.parse("2027-01-31 23:59:59.999999")
      )
    end

    it "uses the segment period for arrears" do
      expect(boundaries).to have_attributes(
        from_datetime: billing_segment.started_at,
        charges_from_datetime: billing_segment.started_at,
        charges_to_datetime: billing_segment.ended_at
      )
    end

    context "with an advance card" do
      let(:rate_card) { build(:rate_card, :advance, organization:, product:, currency: "USD", proration: false) }

      it "keeps the segment start for standard pricing" do
        expect(boundaries).to have_attributes(
          from_datetime: billing_segment.started_at,
          charges_from_datetime: billing_segment.started_at,
          charges_to_datetime: billing_segment.ended_at
        )
      end

      context "with a maximum aggregation timestamp" do
        let(:max_timestamp) { Time.zone.parse("2027-01-20 23:59:59 UTC") }
        let(:event) { nil }
        let(:source) { described_class.new(billing_segment:, max_timestamp:) }

        it "preserves the cutoff through pricing bucket sources and boundaries" do
          bucket = source.pricing_buckets(event:).sole

          expect(source.boundaries.max_timestamp).to eq(max_timestamp)
          expect(bucket.boundaries.max_timestamp).to eq(max_timestamp)
        end
      end

      context "with prorated recurring advance billing" do
        let(:rate_card) { build(:rate_card, :advance, organization:, product:, currency: "USD", proration: true) }
        let(:billable_metric) do
          build(:billable_metric, organization:, aggregation_type: :unique_count_agg, field_name: "user_id", recurring: true)
        end
        let(:proration_ratio) { 25.fdiv(31) }
        let(:billing_segment) do
          build(
            :billing_segment,
            organization:,
            contract_rate_card:,
            rate_card_rate:,
            cycle_started_at: Time.zone.parse("2026-10-01"),
            started_at: Time.zone.parse("2026-10-07"),
            ended_at: Time.zone.parse("2026-10-31 23:59:59.999999"),
            proration_ratio:
          )
        end

        it "uses the full anchored cycle duration without changing the segment window" do
          expect(boundaries).to have_attributes(
            from_datetime: billing_segment.started_at,
            to_datetime: billing_segment.ended_at,
            charges_from_datetime: billing_segment.started_at,
            charges_to_datetime: billing_segment.ended_at,
            charges_duration: 31
          )
        end

        context "with a nonrecurring metric" do
          let(:billable_metric) do
            build(:billable_metric, organization:, aggregation_type: :unique_count_agg, field_name: "user_id", recurring: false)
          end

          it "keeps the segment duration" do
            expect(boundaries.charges_duration).to eq(billing_segment.duration_in_days)
          end
        end

        context "without proration" do
          let(:rate_card) { build(:rate_card, :advance, organization:, product:, currency: "USD", proration: false) }

          it "keeps the segment duration" do
            expect(boundaries.charges_duration).to eq(billing_segment.duration_in_days)
          end
        end

        context "with a zero proration ratio" do
          let(:proration_ratio) { 0 }

          it "safely keeps the segment duration" do
            expect(boundaries.charges_duration).to eq(billing_segment.duration_in_days)
          end
        end
      end

      context "with graduated pricing" do
        let(:rate_model) { "graduated" }

        it "resets aggregation at the rate segment while retaining its service period and duration" do
          expect(boundaries).to have_attributes(
            from_datetime: billing_segment.started_at,
            to_datetime: billing_segment.ended_at,
            charges_from_datetime: billing_segment.started_at,
            charges_to_datetime: billing_segment.ended_at,
            charges_duration: billing_segment.duration_in_days,
            timestamp: billing_segment.billing_at
          )
        end

        context "with a recurring metric" do
          let(:billable_metric) do
            build(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "amount", recurring: true)
          end

          it "keeps the segment start" do
            expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
          end
        end
      end

      context "with graduated percentage pricing" do
        let(:rate_model) { "graduated_percentage" }

        it "keeps aggregation within the rate segment" do
          expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
        end
      end

      %w[package percentage custom dynamic].each do |model|
        context "with #{model} pricing" do
          let(:rate_model) { model }

          it "keeps aggregation within the rate segment" do
            expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
          end
        end
      end

      context "with a graduated rate override on a standard rate" do
        let(:rate_override) { build(:rate_override, organization:, rate_model: "graduated") }

        it "keeps the segment start with a graduated override" do
          expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
        end
      end

      context "with a standard rate override on a graduated rate" do
        let(:rate_model) { "graduated" }
        let(:rate_override) { build(:rate_override, organization:, rate_model: "standard") }

        it "keeps the segment start for the effective standard model" do
          expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
        end
      end
    end

    context "with graduated arrears pricing" do
      let(:rate_model) { "graduated" }

      it "keeps the full-segment aggregation window" do
        expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
      end
    end

    context "with prorated recurring arrears billing" do
      let(:rate_card) { build(:rate_card, organization:, product:, currency: "USD", proration: true) }
      let(:billable_metric) do
        build(:billable_metric, organization:, aggregation_type: :unique_count_agg, field_name: "user_id", recurring: true)
      end
      let(:proration_ratio) { 25.fdiv(31) }
      let(:billing_segment) do
        build(
          :billing_segment,
          organization:,
          contract_rate_card:,
          rate_card_rate:,
          cycle_started_at: Time.zone.parse("2026-10-01"),
          started_at: Time.zone.parse("2026-10-07"),
          ended_at: Time.zone.parse("2026-10-31 23:59:59.999999"),
          proration_ratio:
        )
      end

      it "uses the full anchored cycle duration without changing the segment window" do
        expect(boundaries).to have_attributes(
          from_datetime: billing_segment.started_at,
          to_datetime: billing_segment.ended_at,
          charges_from_datetime: billing_segment.started_at,
          charges_to_datetime: billing_segment.ended_at,
          charges_duration: 31
        )
      end

      context "with a nonrecurring metric" do
        let(:billable_metric) do
          build(:billable_metric, organization:, aggregation_type: :unique_count_agg, field_name: "user_id", recurring: false)
        end

        it "keeps the segment duration" do
          expect(boundaries.charges_duration).to eq(billing_segment.duration_in_days)
        end
      end

      context "without proration" do
        let(:rate_card) { build(:rate_card, organization:, product:, currency: "USD", proration: false) }

        it "keeps the segment duration" do
          expect(boundaries.charges_duration).to eq(billing_segment.duration_in_days)
        end
      end

      context "with a zero proration ratio" do
        let(:proration_ratio) { 0 }

        it "safely keeps the segment duration" do
          expect(boundaries.charges_duration).to eq(billing_segment.duration_in_days)
        end
      end
    end
  end

  describe "#aggregation_boundaries" do
    subject(:aggregation_boundaries) { source.aggregation_boundaries }

    let(:billable_metric) { build(:sum_billable_metric, organization:, recurring: false) }
    let(:contract_started_at) { Time.zone.parse("2026-09-01 14:00:00") }

    before { contract_rate_card.contract.started_at = contract_started_at }

    it "reads usage from the contract's start and keeps the segment's coverage" do
      expect(aggregation_boundaries).to include(
        from_datetime: contract_started_at, to_datetime: billing_segment.ended_at, charges_duration: 30
      )
      expect(source.boundaries).to have_attributes(charges_from_datetime: billing_segment.started_at, charges_duration: 30)
    end
  end

  describe "fee identity" do
    it "exposes product fee attributes individually" do
      expect(source).to have_attributes(
        fee_type: :product, invoiceable: product, contract: billing_segment.contract,
        contract_rate_card:, rate_card_rate:, rate_override: nil
      )
    end
  end

  describe "#applied_pricing_unit" do
    it "returns nil when the segment has no pricing unit" do
      expect(source.applied_pricing_unit).to be_nil
    end

    context "with a pricing unit" do
      let(:pricing_unit) { build(:pricing_unit, organization:) }
      let(:rate_card) do
        build(:rate_card, organization:, product:, currency: "USD", applied_pricing_unit_code: pricing_unit.code)
      end
      let(:rate_card_rate) do
        build(:rate_card_rate, organization:, rate_card:, rate_properties:, applied_pricing_unit_conversion_rate: BigDecimal("0.5"))
      end

      it "returns the in-memory amount adapter with the unit and conversion rate" do
        expect(source.applied_pricing_unit).to have_attributes(
          pricing_unit:,
          conversion_rate: BigDecimal("0.5")
        )
      end
    end
  end

  describe "invoice policy" do
    let(:rate_card) do
      build(
        :rate_card,
        :advance,
        organization:,
        product:,
        currency: "USD",
        display_on_invoice: false,
        regroup_paid_fees: :invoice
      )
    end

    it "reads visibility and regrouping from the segment rate card" do
      expect(source.display_on_invoice?).to be(false)
      expect(source.regroup_paid_fees_invoice?).to be(true)
    end
  end

  describe "#pricing_buckets" do
    subject(:pricing_buckets) { source.pricing_buckets(event:) }

    let(:billable_metric) { create(:billable_metric, organization:) }
    let(:product) { create(:product, organization:, billable_metric:) }
    let(:product_filter) { create(:product_filter, organization:, product:) }
    let(:rate_card) { create(:rate_card, organization:, product:, product_filter:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, rate_card:, effective_date: Date.new(2026, 9, 1)) }
    let(:region_filter) do
      create(:billable_metric_filter, organization:, billable_metric:, key: "region", values: %w[eu us])
    end
    let(:event) do
      build(
        :common_event,
        organization_id: organization.id,
        code: billable_metric.code,
        properties: {"region" => "eu"}
      )
    end

    before do
      create(
        :product_filter_value,
        organization:,
        product_filter:,
        billable_metric_filter: region_filter,
        value: "eu"
      )
    end

    context "without an event" do
      let(:event) { nil }

      it "returns the rate card product filter" do
        expect(pricing_buckets.sole).to have_attributes(product_filter:)
      end

      context "when the explicit product filter is empty" do
        before { product_filter.values.destroy_all }

        it "does not create an empty-filter fee bucket" do
          expect(pricing_buckets).to be_empty
        end
      end
    end

    context "when the event matches the rate card product filter" do
      it "returns the matching product filter" do
        expect(pricing_buckets.sole).to have_attributes(product_filter:)
      end
    end

    context "when the event does not match the rate card product filter" do
      let(:event) do
        build(
          :common_event,
          organization_id: organization.id,
          code: billable_metric.code,
          properties: {"region" => "us"}
        )
      end

      it "returns no pricing buckets" do
        expect(pricing_buckets).to be_empty
      end
    end

    context "when a more specific product filter wins for the event" do
      let(:event) do
        build(:common_event, organization_id: organization.id, code: billable_metric.code,
          properties: {"region" => "eu", "kind" => "paid"})
      end

      let(:precise_filter) { create(:product_filter, organization:, product:, created_at: 1.day.from_now) }
      let(:precise_filter_priced) { true }

      before do
        kind_filter = create(:billable_metric_filter, organization:, billable_metric:, key: "kind", values: ["paid"])
        create(:product_filter_value, organization:, product_filter: precise_filter,
          billable_metric_filter: region_filter, value: "eu")
        create(:product_filter_value, organization:, product_filter: precise_filter,
          billable_metric_filter: kind_filter, value: "paid")
        if precise_filter_priced
          precise_rate_card = create(:rate_card, organization:, product:, product_filter: precise_filter)
          create(:rate_card_rate, organization:, rate_card: precise_rate_card, effective_from: Time.utc(2026, 1, 1))
          create(:contract_rate_card, organization:, contract: contract_rate_card.contract, rate_card: precise_rate_card,
            effective_date: Date.new(2026, 9, 1))
        end
      end

      it "does not assign current usage to the less-specific rate-card filter bucket" do
        expect(pricing_buckets).to be_empty
      end

      context "when the contract does not price the more specific filter" do
        let(:precise_filter_priced) { false }

        it "assigns the usage to the rate-card filter bucket" do
          expect(pricing_buckets.sole).to have_attributes(product_filter:)
        end
      end
    end

    context "when the event belongs to the default bucket" do
      let(:rate_card) { create(:rate_card, organization:, product:) }
      let(:event) do
        build(
          :common_event,
          organization_id: organization.id,
          code: billable_metric.code,
          properties: {"region" => "us"}
        )
      end

      it "returns the default bucket" do
        expect(pricing_buckets.sole).to have_attributes(product_filter: nil)
      end
    end
  end

  describe "#matching_and_ignored_filters" do
    subject(:service_result) { source.matching_and_ignored_filters }

    let(:source) { described_class.new(billing_segment:, product_filter:) }
    let(:product_filter) { nil }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, rate_card:, effective_date: Date.new(2026, 9, 1)) }

    it "memoizes the result per source without sharing it with a new filter source" do
      allow(Events::BillingPeriodFilters::MatchingAndIgnoredService).to receive(:call).and_return(BaseResult.new)

      result = source.matching_and_ignored_filters

      expect(source.matching_and_ignored_filters).to equal(result)
      expect(Events::BillingPeriodFilters::MatchingAndIgnoredService).to have_received(:call).once

      source.with_filter(nil).matching_and_ignored_filters

      expect(Events::BillingPeriodFilters::MatchingAndIgnoredService).to have_received(:call).twice
    end

    context "when product_filter is nil and the product has no filters" do
      it "returns empty matching and ignored filters" do
        expect(service_result).to be_a(Events::BillingPeriodFilters::MatchingAndIgnoredService::Result)
        expect(service_result).to have_attributes(matching_filters: {}, ignored_filters: [])
      end
    end

    context "when the product has filters" do
      let(:region) { create(:billable_metric_filter, organization:, billable_metric:, key: "region", values: %w[us eu]) }
      let(:size) { create(:billable_metric_filter, organization:, billable_metric:, key: "size", values: %w[512 1024]) }
      let(:us_filter) { create(:product_filter, organization:, product:) }
      let(:specific_filter) { create(:product_filter, organization:, product:) }
      let(:all_regions_filter) { create(:product_filter, organization:, product:) }

      before do
        create(:product_filter_value, organization:, product_filter: us_filter, billable_metric_filter: region, value: "us")
        create(:product_filter_value, organization:, product_filter: specific_filter, billable_metric_filter: region, value: "us")
        create(:product_filter_value, organization:, product_filter: specific_filter, billable_metric_filter: size, value: "512")
        create(:product_filter_value, organization:, product_filter: all_regions_filter, billable_metric_filter: region, value: nil)
      end

      context "when product_filter is nil" do
        it "excludes all product filters with nil values expanded to configured values" do
          expect(service_result.matching_filters).to eq({})
          expect(service_result.ignored_filters).to eq([{"region" => %w[us eu]}])
        end

        it "uses an empty filter only for matching without persisting or selecting it" do
          source

          expect { service_result }.not_to change(ProductFilter, :count)
          expect(source).to have_attributes(product_filter: nil, selected_filter: nil)
          expect(service_result).to eq(
            source.with_filter(ProductFilter.new(organization:, product:)).matching_and_ignored_filters
          )
        end
      end

      context "with an explicit filter value" do
        let(:product_filter) { us_filter }

        context "when the contract prices only the selected filter" do
          let(:rate_card) { build(:rate_card, organization:, product:, product_filter: us_filter, currency: "USD") }

          it "does not exclude the unpriced more specific filter" do
            expect(service_result.matching_filters).to eq("region" => ["us"])
            expect(service_result.ignored_filters).to eq([])
          end
        end

        it "excludes the more specific filter and the remaining configured region" do
          expect(service_result.matching_filters).to eq("region" => ["us"])
          expect(service_result.ignored_filters).to eq([{"region" => ["us"], "size" => ["512"]}])
        end

        it "uses default-bucket exclusions when the selected filter is cleared" do
          default_source = source.with_filter(nil)
          result = default_source.matching_and_ignored_filters

          expect(default_source.properties).to eq(segment_rate_properties)
          expect(default_source).to have_attributes(product_filter: nil, selected_filter: nil)
          expect(result.matching_filters).to eq({})
          expect(result.ignored_filters).to eq([{"region" => %w[us eu]}])
        end
      end

      context "with the most specific product filter" do
        let(:product_filter) { specific_filter }

        it "matches both keys without excluding broader filters" do
          expect(service_result.matching_filters).to eq("region" => ["us"], "size" => ["512"])
          expect(service_result.ignored_filters).to eq([])
        end
      end

      context "with a nil product filter value" do
        let(:product_filter) { all_regions_filter }

        it "matches all configured values rather than nil or arbitrary values carrying the key" do
          expect(product_filter.to_h).to eq("region" => [nil])
          expect(service_result.matching_filters).to eq("region" => %w[us eu])
          expect(service_result.ignored_filters).to eq([{"region" => ["us"]}])
        end
      end
    end
  end

  describe "#properties" do
    it "uses the stored billing segment rate properties" do
      expect(source.properties).to eq(segment_rate_properties)
    end
  end

  describe "#pricing_structure" do
    it "uses the billing segment rate and stored properties" do
      expect(source.pricing_structure).to have_attributes(
        charge_model: "standard",
        properties: source.properties,
        prorated: true,
        accepts_target_wallet: false,
        currency: Money::Currency.new("USD")
      )
    end
  end

  describe "#elapsed_period_ratio" do
    it "returns elapsed progress instead of persisted service proration" do
      billing_segment.customer.timezone = "UTC"

      travel_to(Time.utc(2026, 9, 10)) do
        expect(source.elapsed_period_ratio).to eq(10.fdiv(30))
      end
    end
  end

  describe "#pricing_group_keys" do
    let(:segment_rate_properties) { {"pricing_group_keys" => %w[region country region]} }

    it "returns unique keys in their configured order without exposing the stored array" do
      keys = source.pricing_group_keys

      expect(keys).to eq(%w[region country])
      keys.delete("region")
      expect(source.pricing_group_keys).to eq(%w[region country])
      expect(segment_rate_properties.fetch("pricing_group_keys")).to eq(%w[region country region])
    end
  end
end
