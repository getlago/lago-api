# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::ChargeService::MeteredItem do
  subject(:metered_item) { described_class.from_charge(charge:, boundaries:) }

  let(:organization) { create(:organization) }
  let(:subscription) { create(:subscription, organization:) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:) }
  let(:boundaries) do
    BillingPeriodBoundaries.new(
      from_datetime: Time.zone.parse("2022-03-01"),
      to_datetime: Time.zone.parse("2022-03-31").end_of_day,
      charges_from_datetime: Time.zone.parse("2022-03-01"),
      charges_to_datetime: Time.zone.parse("2022-03-31").end_of_day,
      charges_duration: 31,
      timestamp: Time.zone.parse("2022-04-01")
    )
  end

  describe ".from_charge" do
    it "builds a metered item backed by a charge source" do
      expect(metered_item.charge).to eq(charge)
      expect(metered_item.boundaries).to eq(boundaries)
      expect(metered_item.billable_metric).to eq(billable_metric)
      expect(metered_item).to have_attributes(fee_type: :charge, invoiceable: charge)
    end

    context "when the event is not wrapped in Events::Common" do
      let(:event) { create(:event, organization:) }

      it "raises an argument error" do
        expect do
          described_class.from_charge(charge:, boundaries:, event:)
        end.to raise_error(ArgumentError, "event must be wrapped in Events::Common")
      end
    end
  end

  describe ".from_billing_segment" do
    let(:billable_metric) do
      build(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "amount", recurring: true)
    end
    let(:product) { build(:product, organization:, billable_metric:) }
    let(:rate_card) { build(:rate_card, organization:, product:, currency: "USD", proration: true) }
    let(:contract) { build(:contract, organization:, started_at: Time.utc(2026, 1, 1)) }
    let(:contract_rate_card) { build(:contract_rate_card, organization:, contract:, rate_card:) }
    let(:rate_card_rate) do
      build(:rate_card_rate, organization:, rate_card:, rate_model: "standard", rate_properties: {"amount" => "42"})
    end
    let(:billing_segment) do
      build(
        :billing_segment,
        organization:,
        contract: contract_rate_card.contract,
        customer: contract_rate_card.contract.customer,
        contract_rate_card:,
        rate_card_rate:,
        currency: "USD",
        rate_properties: {"amount" => "24"},
        proration_ratio: 1.0,
        billing_at: Time.zone.parse("2026-10-01"),
        cycle_started_at: Time.zone.parse("2026-09-01"),
        started_at: Time.zone.parse("2026-09-01"),
        ended_at: Time.zone.parse("2026-09-30").end_of_day
      )
    end
    let(:max_timestamp) { Time.zone.parse("2026-09-15 12:34:56") }

    context "with a weighted sum and a coverage window" do
      subject(:bucket) do
        described_class.from_billing_segment(billing_segment:, cycle_coverage_window:, max_timestamp:, cycle_duration_in_days:).pricing_buckets.sole
      end

      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
      let(:billable_metric) { build(:weighted_sum_billable_metric, organization:) }
      let(:rate_card) { build(:rate_card, organization:, product:, billing_timing: :arrears) }
      let(:cycle_coverage_window) { Time.utc(2027, 1, 1)...Time.utc(2027, 2, 1) }
      let(:billing_segment) do
        build(:billing_segment, organization:, customer: contract.customer, contract:, contract_rate_card:, rate_card_rate:,
          started_at: Time.utc(2027, 1, 16), ended_at: BillingSegment.inclusive_end(cycle_coverage_window.end))
      end
      let(:max_timestamp) { Time.utc(2027, 1, 17) }
      let(:cycle_duration_in_days) { nil }

      it "weights elapsed segment usage against the full cycle while retaining the fee's coverage" do
        expect(bucket.aggregation_boundaries).to eq(from_datetime: billing_segment.started_at, to_datetime: max_timestamp,
          charges_duration: 31, max_timestamp:)
        expect(bucket.boundaries).to have_attributes(charges_duration: 16, charges_to_datetime: billing_segment.ended_at)
      end

      context "when the customer's timezone differs from the card's" do
        let(:customer) { build(:customer, organization:, timezone: "Africa/Johannesburg") }
        let(:contract) { build(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
        let(:contract_rate_card) { build(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "Europe/Paris") }
        let(:cycle_coverage_window) { Time.utc(2027, 2, 28, 23)...Time.utc(2027, 3, 31, 22) }
        let(:billing_segment) do
          build(:billing_segment, organization:, customer:, contract:, contract_rate_card:, rate_card_rate:,
            started_at: Time.utc(2027, 3, 15, 23), ended_at: BillingSegment.inclusive_end(cycle_coverage_window.end))
        end
        let(:max_timestamp) { Time.utc(2027, 3, 17) }

        it "counts the 31 Paris midnights in March even though Johannesburg counts 30" do
          expect(bucket.aggregation_boundaries.fetch(:charges_duration)).to eq(31)
        end
      end

      context "when the weighted sum is recurring" do
        let(:billable_metric) { build(:weighted_sum_billable_metric, :recurring, organization:) }

        it "projects the current balance to the segment end while capping event timestamps" do
          expect(bucket.aggregation_boundaries).to eq(from_datetime: billing_segment.started_at,
            to_datetime: billing_segment.ended_at, charges_duration: 31, max_timestamp:)
        end

        context "with a saved full-cycle duration and segment scope" do
          let(:contract_rate_card) { build(:contract_rate_card, organization:, contract:, rate_card:, billing_scope: :segment) }
          let(:cycle_duration_in_days) { 31 }
          let(:cycle_coverage_window) { Time.utc(2027, 1, 16)...Time.utc(2027, 2, 1) }

          it "weights by the saved cycle duration without extending the fee or reading future events" do
            expect(bucket.aggregation_boundaries).to eq(from_datetime: billing_segment.started_at,
              to_datetime: billing_segment.ended_at, charges_duration: 31, max_timestamp:)
            expect(bucket.boundaries).to have_attributes(charges_duration: 16, charges_to_datetime: billing_segment.ended_at)
          end
        end
      end

      context "when the card bills per segment" do
        let(:contract_rate_card) { build(:contract_rate_card, organization:, contract:, rate_card:, billing_scope: :segment) }

        it "keeps the segment denominator and ordinary event cutoff" do
          expect(bucket.aggregation_boundaries).to eq(from_datetime: billing_segment.started_at, to_datetime: billing_segment.ended_at,
            charges_duration: 16, max_timestamp:)
        end
      end
    end

    describe "#filtered_for_charge_boundaries" do
      subject(:properties) { described_class.from_billing_segment(billing_segment: billing_segment).filtered_for_charge_boundaries.as_json }

      it "preserves microsecond precision in contract fee properties" do
        expect(properties.slice("from_datetime", "to_datetime", "charges_from_datetime", "charges_to_datetime")).to eq(
          "from_datetime" => "2026-09-01T00:00:00.000000Z",
          "to_datetime" => "2026-09-30T23:59:59.999999Z",
          "charges_from_datetime" => "2026-09-01T00:00:00.000000Z",
          "charges_to_datetime" => "2026-09-30T23:59:59.999999Z"
        )
      end
    end

    it "builds a metered item backed by a billing segment source" do
      metered_item = described_class.from_billing_segment(billing_segment:)

      expect(metered_item.billing_segment).to eq(billing_segment)
      expect(metered_item.charge_id).to be_nil
      expect(metered_item).not_to be_dynamic
      expect(metered_item.billable_metric).to eq(billable_metric)
      expect(metered_item.properties).to eq("amount" => "24")
      expect(metered_item.pricing_structure.product_catalog).to eq(true)
      travel_to(Time.utc(2026, 10, 2)) do
        expect(metered_item.elapsed_period_ratio).to eq(1.0)
      end
      expect(metered_item.currency).to eq(Money::Currency.new("USD"))
      expect(metered_item.boundaries).to have_attributes(
        charges_from_datetime: billing_segment.started_at,
        charges_to_datetime: billing_segment.ended_at,
        charges_duration: 30,
        timestamp: billing_segment.billing_at
      )
    end

    it "passes the optional max timestamp to the billing segment source" do
      metered_item = described_class.from_billing_segment(billing_segment:, max_timestamp:)

      expect(metered_item.source.max_timestamp).to eq(max_timestamp)
      expect(metered_item.boundaries.max_timestamp).to eq(max_timestamp)
    end

    it "defaults absent attributes without masking segment references" do
      expect(described_class.from_billing_segment(billing_segment:)).to have_attributes(
        charge_filter: nil, product_filter: nil, contract: billing_segment.contract,
        rate_card_rate:, rate_override: nil, fee_type: :product, invoiceable: product
      )
    end

    it "reflects the segment rate model and prefers the override model" do
      metered_item = described_class.from_billing_segment(billing_segment:)
      rate_card_rate.rate_model = "dynamic"
      expect(metered_item).to be_dynamic

      billing_segment.rate_override = build(:rate_override, organization:, rate_model: "standard")
      expect(metered_item).not_to be_dynamic
      expect(metered_item.rate_override).to eq(billing_segment.rate_override)
    end

    context "when the billing segment rate model is percentage" do
      let(:rate_card_rate) do
        build(:rate_card_rate, organization:, rate_card:, rate_model: "percentage", rate_properties: {"rate" => "0.1"})
      end

      it "identifies the percentage rate model" do
        metered_item = described_class.from_billing_segment(billing_segment:)

        expect(metered_item).to have_attributes(charge_model: "percentage", percentage?: true, graduated_percentage?: false)
      end
    end

    it "uses the selected product filter and supports an explicit default bucket" do
      product_filter = build(:product_filter, organization:, product:, id: SecureRandom.uuid)
      rate_card.product_filter = product_filter
      metered_item = described_class.from_billing_segment(billing_segment:)

      expect(metered_item).to have_attributes(product_filter: nil, selected_filter: nil, filter_id: nil)

      filtered_item = metered_item.with_filter(product_filter)

      expect(filtered_item).to have_attributes(product_filter:, selected_filter: product_filter, filter_id: product_filter.id)
      expect(filtered_item.with_filter(nil)).to have_attributes(product_filter: nil, selected_filter: nil, filter_id: nil)
    end

    it "builds aggregation options from the stored segment properties" do
      billing_segment.rate_properties = {
        "free_units_per_events" => "2", "free_units_per_total_aggregation" => "3"
      }
      rate_card.billing_timing = :advance

      expect(described_class.from_billing_segment(billing_segment:).aggregation_options(current_usage: false)).to eq(
        free_units_per_events: 2,
        free_units_per_total_aggregation: 3.to_d,
        is_current_usage: false,
        is_pay_in_advance: true
      )
    end

    describe "#boundaries" do
      subject(:boundaries) { metered_item.boundaries }

      let(:metered_item) { described_class.from_billing_segment(billing_segment:, event:) }
      let(:event) do
        build(:common_event, organization:, billable_metric:, timestamp: Time.zone.parse("2027-01-20"))
      end
      let(:billable_metric) do
        build(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "amount", recurring: false)
      end
      let(:rate_card) { build(:rate_card, :advance, organization:, product:, currency: "USD", proration: false) }
      let(:rate_model) { "standard" }
      let(:rate_card_rate) do
        build(:rate_card_rate, organization:, rate_card:, rate_model:, rate_properties: {"amount" => "2"})
      end
      let(:rate_override) { nil }
      let(:billing_segment) do
        build(:billing_segment, organization:, contract:, contract_rate_card:, rate_card_rate:, rate_override:,
          cycle_started_at: Time.zone.parse("2027-01-01"),
          started_at: Time.zone.parse("2027-01-15"),
          ended_at: Time.zone.parse("2027-01-31 23:59:59.999999"))
      end

      it "keeps standard pricing within the rate segment" do
        expect(boundaries).to have_attributes(
          from_datetime: billing_segment.started_at,
          charges_from_datetime: billing_segment.started_at,
          to_datetime: billing_segment.ended_at
        )
      end

      context "with a graduated model" do
        let(:rate_model) { "graduated" }

        it "resets nonrecurring advance aggregation at the rate segment" do
          expect(metered_item).to be_graduated
          expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
          expect(metered_item.aggregation_boundaries[:from_datetime]).to eq(billing_segment.started_at)
          expect(boundaries.from_datetime).to eq(billing_segment.started_at)
        end

        context "with a recurring metric" do
          let(:billable_metric) do
            build(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "amount", recurring: true)
          end

          it "does not widen the recurring aggregation window" do
            expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
          end
        end

        context "with an arrears card" do
          let(:rate_card) { build(:rate_card, organization:, product:, currency: "USD", proration: false) }

          it "keeps the segment start" do
            expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
          end
        end
      end

      context "with a graduated percentage model" do
        let(:rate_model) { "graduated_percentage" }

        it "keeps aggregation within the rate segment" do
          expect(metered_item).to be_graduated_percentage
          expect(metered_item).not_to be_graduated
          expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
        end
      end

      %w[package percentage custom dynamic].each do |model|
        context "with a #{model} model" do
          let(:rate_model) { model }

          it "keeps aggregation within the rate segment" do
            expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
          end
        end
      end

      context "with a graduated rate override on a standard rate" do
        let(:rate_override) { build(:rate_override, organization:, rate_model: "graduated") }

        it "keeps the segment start with a graduated override" do
          expect(metered_item).to be_graduated
          expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
        end
      end

      context "with a standard rate override on a graduated rate" do
        let(:rate_model) { "graduated" }
        let(:rate_override) { build(:rate_override, organization:, rate_model: "standard") }

        it "keeps the segment start for the effective standard model" do
          expect(metered_item).not_to be_graduated
          expect(boundaries.charges_from_datetime).to eq(billing_segment.started_at)
        end
      end
    end
  end

  describe "delegations" do
    it "defaults attributes that do not apply to a charge" do
      expect(metered_item).to have_attributes(
        billing_segment: nil, product_filter: nil, contract: nil, rate_card_rate: nil, rate_override: nil
      )
    end

    it "exposes charge source behavior" do
      expect(metered_item.organization_id).to eq(charge.organization_id)
      expect(metered_item.currency).to eq(charge.plan.amount.currency)
      expect(metered_item.properties).to eq(charge.properties)
      expect(metered_item.pricing_structure).to be_a(ChargeModels::PricingStructure)
      expect(metered_item).to have_attributes(
        charge_id: charge.id,
        charge_model: "standard",
        dynamic?: false,
        percentage?: false,
        graduated_percentage?: false,
        charge_filter: nil,
        pay_in_advance?: false,
        prorated?: false,
        invoiceable?: true,
        applied_pricing_unit: nil
      )
    end
  end

  describe "#dynamic?" do
    it "reflects the backing charge's pricing model" do
      charge.charge_model = "dynamic"

      expect(metered_item).to be_dynamic
    end
  end

  describe "rate model predicates" do
    context "when the charge model is percentage" do
      let(:charge) { create(:percentage_charge, plan: subscription.plan, billable_metric:) }

      it "identifies the percentage rate model" do
        expect(metered_item).to have_attributes(charge_model: "percentage", percentage?: true, graduated_percentage?: false)
      end
    end

    context "when the charge model is graduated percentage", :premium do
      let(:charge) { create(:graduated_percentage_charge, plan: subscription.plan, billable_metric:) }

      it "identifies the graduated percentage rate model" do
        expect(metered_item).to have_attributes(charge_model: "graduated_percentage", percentage?: false, graduated_percentage?: true)
      end
    end
  end

  describe "#aggregation_options" do
    it "uses charge properties and current usage flags" do
      charge.properties = {"free_units_per_events" => "2", "free_units_per_total_aggregation" => "3"}

      expect(metered_item.aggregation_options(current_usage: true)).to eq(
        free_units_per_events: 2,
        free_units_per_total_aggregation: 3.to_d,
        is_current_usage: true,
        is_pay_in_advance: false
      )
    end

    it "defaults missing free units to zero" do
      expect(metered_item.aggregation_options(current_usage: false)).to eq(
        free_units_per_events: 0,
        free_units_per_total_aggregation: 0.to_d,
        is_current_usage: false,
        is_pay_in_advance: false
      )
    end
  end

  describe "#grouped_by_values" do
    let(:event_properties) { {} }
    let(:event) do
      Events::CommonFactory.new_instance(source: create(:event, organization:, properties: event_properties))
    end
    let(:metered_item) { described_class.from_charge(charge:, boundaries:, event:) }

    it "returns an empty hash without an event" do
      metered_item = described_class.from_charge(charge:, boundaries:)

      expect(metered_item.grouped_by_values).to eq({})
    end

    it "returns an empty hash without grouping properties" do
      expect(metered_item.grouped_by_values).to eq({})
    end

    context "with pricing_group_keys properties" do
      let(:event_properties) { {"cloud" => "aws", "region" => "us-east-1"} }

      before { charge.properties = {"pricing_group_keys" => ["cloud", "region"]} }

      it "uses values from the event properties" do
        expect(metered_item.grouped_by_values).to eq("cloud" => "aws", "region" => "us-east-1")
      end

      it "keeps configured keys when an event property is absent" do
        event_properties.delete("region")

        expect(metered_item.grouped_by_values).to eq("cloud" => "aws", "region" => nil)
      end

      it "stores a blank event property as nil" do
        event_properties["region"] = ""

        expect(metered_item.grouped_by_values).to eq("cloud" => "aws", "region" => nil)
      end

      it "stores non-string event properties as text, as the grouped reads return them" do
        event_properties.merge!("cloud" => false, "region" => 1)

        expect(metered_item.grouped_by_values).to eq("cloud" => "false", "region" => "1")
      end
    end

    context "with legacy grouped_by properties" do
      let(:event_properties) { {"cloud" => "aws"} }

      before { charge.properties = {"grouped_by" => ["cloud"]} }

      it "uses the legacy grouping keys" do
        expect(metered_item.grouped_by_values).to eq("cloud" => "aws")
      end
    end

    context "with both grouping property formats" do
      let(:event_properties) { {"cloud" => "aws", "region" => "us-east-1"} }

      before { charge.properties = {"pricing_group_keys" => ["cloud"], "grouped_by" => ["region"]} }

      it "prefers pricing group keys" do
        expect(metered_item.grouped_by_values).to eq("cloud" => "aws")
      end
    end

    context "when the charge accepts a target wallet", :premium do
      let(:event_properties) { {"cloud" => "aws", "target_wallet_code" => "wallet-1"} }

      before do
        organization.update!(premium_integrations: ["events_targeting_wallets"])
        charge.update!(
          accepts_target_wallet: true,
          properties: {"pricing_group_keys" => ["cloud"], "amount" => "10"}
        )
      end

      it "includes the target wallet code" do
        expect(metered_item.grouped_by_values).to eq("cloud" => "aws", "target_wallet_code" => "wallet-1")
      end

      context "without a target wallet code" do
        let(:event_properties) { {"cloud" => "aws"} }

        it "omits the target wallet grouping key" do
          expect(metered_item.grouped_by_values).to eq("cloud" => "aws")
        end
      end
    end
  end

  describe "#with_filter" do
    let(:charge_filter) { create(:charge_filter, charge:, properties: {amount: "30"}) }

    it "returns a new metered item with the selected charge filter" do
      filtered_item = metered_item.with_filter(charge_filter)

      expect(filtered_item).not_to eq(metered_item)
      expect(filtered_item.charge).to eq(charge)
      expect(filtered_item.charge_filter).to eq(charge_filter)
      expect(filtered_item.properties).to eq(charge_filter.properties)
      expect(filtered_item.filter_id).to eq(charge_filter.id)
      expect(metered_item.filter_id).to be_nil
    end

    it "forwards property overrides" do
      filtered_item = metered_item.with_filter(charge_filter, properties: {"amount" => "40"})

      expect(filtered_item).to have_attributes(charge_filter:, properties: {"amount" => "40"})
    end
  end

  describe "#filtered_for_charge_boundaries" do
    it "returns fee properties without fixed charge boundaries" do
      expect(metered_item.filtered_for_charge_boundaries).to include(
        "charges_from_datetime" => Time.zone.parse("2022-03-01"),
        "charges_to_datetime" => Time.zone.parse("2022-03-31").end_of_day,
        "charges_duration" => 31,
        "fixed_charges_from_datetime" => nil,
        "fixed_charges_to_datetime" => nil,
        "fixed_charges_duration" => nil
      )
    end
  end
end
