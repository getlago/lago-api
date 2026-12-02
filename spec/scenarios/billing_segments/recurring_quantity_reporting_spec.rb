# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Recurring metered quantities across a cycle rate change" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
  let(:start) { Time.utc(2027, 1, 1) }
  let(:switch) { Time.utc(2027, 1, 16) }
  let(:close) { Time.utc(2027, 2, 1) }
  let(:rate_created_at) { switch }
  let(:query_at) { Time.utc(2027, 1, 21) }
  let(:contract) { create(:contract, organization:, customer:, started_at: start) }
  let(:proration) { false }
  let(:event_properties) { {} }
  let(:pricing_group_keys) { event_properties.keys.map(&:to_s) }
  let(:card) { create(:rate_card, organization:, product: create(:product, organization:, billable_metric: metric), currency: "USD", proration:) }
  let(:expected_daily_groups) { [] }

  around do |example|
    travel_to(start - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create(:rate_card_rate, organization:, rate_card: card, code: "old", effective_from: start,
      rate_properties: {amount: "1", pricing_group_keys:})
    create(:contract_rate_card, organization:, contract:, rate_card: card, billing_scope: "cycle",
      effective_date: start.to_date, billing_anchor_date: start.to_date, next_billing_at: close)
    events_before_rate_change.each { |event| record_event(*event) }
    add_rate
    events_after_rate_change.each { |event| record_event(*event) }
  end

  shared_context "with regional pricing" do
    let(:event_properties) { {region: "EU"} }
    let(:expected_daily_groups) { [expected_daily_quantities.merge("grouped_by" => {"region" => "EU"})] }
  end

  shared_context "when querying before the scheduled rate takes effect" do
    let(:rate_created_at) { Time.utc(2027, 1, 10) }
    let(:query_at) { Time.utc(2027, 1, 11) }
    let(:events_after_rate_change) { [] }
  end

  context "with recurring Unique Count" do
    let(:metric) { create(:billable_metric, organization:, aggregation_type: :unique_count_agg, recurring: true, field_name: "value") }
    let(:events_before_rate_change) { %w[A B].map { |identifier| [start, identifier, {operation_type: "add"}] } }
    let(:events_after_rate_change) { [[switch, "C", {operation_type: "add"}]] }
    let(:expected_current_quantities) { {units: "3.0", events_count: 3} }
    let(:expected_daily_quantities) { {"units" => "3.0", "events_count" => 3, "total_aggregated_units" => "3.0"} }
    let(:expected_invoice_fees) { [[2, 2 * 100], [3, 3 * 200]] }

    shared_examples "closing identifier reporting" do
      it "reports the three active identifiers once and prices both segments on one invoice" do
        usage = current_usage
        expect(usage.slice(*expected_current_quantities.keys)).to eq(expected_current_quantities)
        expect(usage.fetch(:amount_cents)).to eq(usage.fetch(:segments).sum { |segment| segment.fetch(:amount_cents) })

        daily = daily_usage
        expect(daily.slice(*expected_daily_quantities.keys)).to eq(expected_daily_quantities)
        expect(daily.fetch("grouped_usage").map { |group| group.slice("grouped_by", *expected_daily_quantities.keys) })
          .to eq(expected_daily_groups)

        expect(invoice_fees.pluck(:units, :amount_cents)).to eq(expected_invoice_fees)
      end
    end

    include_examples "closing identifier reporting"

    context "with regional pricing" do
      include_context "with regional pricing"

      include_examples "closing identifier reporting"
    end

    context "when all identifiers are removed after the rate change" do
      let(:events_after_rate_change) { %w[A B].map { |identifier| [Time.utc(2027, 1, 18), identifier, {operation_type: "remove"}] } }

      it "keeps the previous segment's amount without restoring its identifier balance" do
        usage = current_usage
        expect(usage.slice(:units, :events_count, :amount_cents)).to eq(units: "0.0", events_count: 0, amount_cents: 2 * 100)
        expect(usage.fetch(:segments).pluck(:amount_cents)).to eq([2 * 100, 0])
        expect(daily_usage.slice("units", "events_count", "total_aggregated_units", "amount_cents"))
          .to eq("units" => "0.0", "events_count" => 0, "total_aggregated_units" => "0.0", "amount_cents" => 2 * 100)
        expect(invoice_fees.pluck(:units, :amount_cents)).to eq([[2, 2 * 100]])
      end
    end

    context "with a scheduled future rate" do
      include_context "when querying before the scheduled rate takes effect"

      it "reports the old rate's two identifiers while the future segment is empty" do
        usage = current_usage
        expect(usage.slice(:units, :events_count, :amount_cents)).to eq(units: "2.0", events_count: 2, amount_cents: 2 * 100)
        expect(usage.fetch(:segments).pluck(:units, :events_count, :amount_cents)).to eq([["2.0", 2, 2 * 100], ["0.0", 0, 0]])
        expect(daily_usage.slice("units", "events_count", "total_aggregated_units", "amount_cents"))
          .to eq("units" => "2.0", "events_count" => 2, "total_aggregated_units" => "2.0", "amount_cents" => 2 * 100)
      end
    end

    context "with proration" do
      let(:proration) { true }
      let(:expected_current_quantities) { {units: "3.0"} }
      let(:expected_daily_quantities) { super().except("events_count") }
      let(:expected_invoice_fees) do
        # Two identifiers for 15 days at $1 and three for 16 days at $2, each over the 31-day cycle.
        [[2, (2 * 15 * 100).quo(31).round], [3, (3 * 16 * 200).quo(31).round]]
      end

      include_examples "closing identifier reporting"

      context "with regional pricing" do
        include_context "with regional pricing"

        include_examples "closing identifier reporting"
      end

      context "when an identifier is removed after the rate change" do
        let(:events_after_rate_change) { [*super(), [Time.utc(2027, 1, 18), "A", {operation_type: "remove"}]] }

        it "reports the two active units while retaining the amounts priced in both segments" do
          usage = current_usage
          expect(usage.fetch(:units)).to eq("2.0")
          expect(usage.fetch(:amount_cents)).to eq(usage.fetch(:segments).sum { |segment| segment.fetch(:amount_cents) })
          expect(daily_usage.slice("units", "total_aggregated_units"))
            .to eq("units" => "2.0", "total_aggregated_units" => "2.0")
        end
      end
    end
  end

  context "with recurring Weighted Sum" do
    let(:metric) do
      create(:billable_metric, organization:, aggregation_type: :weighted_sum_agg, recurring: true, field_name: "value", weighted_interval: :seconds)
    end
    let(:events_before_rate_change) { [[start, 31]] }
    let(:events_after_rate_change) { [[switch, 31]] }
    let(:expected_daily_quantities) { {"units" => "47.0", "events_count" => 2, "total_aggregated_units" => "62.0"} }

    shared_examples "weighted quantity reporting" do
      it "adds the weighted quantities but reports only the closing unweighted balance" do
        # A balance of 31 for 15 old-rate days, then 62 projected over all 16 new-rate days, over 31 cycle days.
        old_units = 31 * 15 / 31
        new_units = 62 * 16 / 31
        usage = current_usage
        expect(usage.slice(:units, :events_count, :amount_cents))
          .to eq(units: "#{old_units + new_units}.0", events_count: 2, amount_cents: old_units * 100 + new_units * 200)

        daily = daily_usage
        expect(daily.slice(*expected_daily_quantities.keys)).to eq(expected_daily_quantities)
        expect(daily.fetch("grouped_usage").map { |group| group.slice("grouped_by", *expected_daily_quantities.keys) })
          .to eq(expected_daily_groups)

        expect(invoice_fees.pluck(:units, :total_aggregated_units, :amount_cents)).to eq([
          [old_units, 31, old_units * 100], [new_units, 62, new_units * 200]
        ])
      end
    end

    include_examples "weighted quantity reporting"

    context "with regional pricing" do
      include_context "with regional pricing"

      include_examples "weighted quantity reporting"
    end

    context "when an eventless segment rounds to zero weighted units" do
      let(:metric) do
        create(:billable_metric, organization:, aggregation_type: :weighted_sum_agg, recurring: true, field_name: "value",
          weighted_interval: :seconds, rounding_function: "floor", rounding_precision: 0)
      end
      let(:events_before_rate_change) { [[start, 1]] }
      let(:events_after_rate_change) { [] }

      it "retains one active unit despite zero weighted units and no events in the new segment" do
        # One active unit for 15 old-rate days and 16 projected new-rate days: both fractions floor to zero.
        usage = current_usage
        expect(usage.slice(:units, :events_count, :amount_cents)).to eq(units: "0.0", events_count: 1, amount_cents: 0)
        expect(usage.fetch(:segments).pluck(:units, :events_count, :amount_cents)).to eq([["0.0", 1, 0], ["0.0", 0, 0]])
        expect(daily_usage.slice("units", "events_count", "total_aggregated_units", "amount_cents"))
          .to eq("units" => "0.0", "events_count" => 1, "total_aggregated_units" => "1.0", "amount_cents" => 0)
      end
    end

    context "with a scheduled future rate" do
      include_context "when querying before the scheduled rate takes effect"

      it "reports weighted usage and the active balance before the future segment begins" do
        # Project the 31 active units through the old segment's 15 days, without pricing the future segment.
        units = 31 * 15 / 31
        usage = current_usage
        expect(usage.slice(:units, :events_count, :amount_cents)).to eq(units: "#{units}.0", events_count: 1, amount_cents: units * 100)
        expect(usage.fetch(:segments).pluck(:units, :events_count, :amount_cents)).to eq([["#{units}.0", 1, units * 100], ["0.0", 0, 0]])
        expect(daily_usage.slice("units", "events_count", "total_aggregated_units", "amount_cents"))
          .to eq("units" => "#{units}.0", "events_count" => 1, "total_aggregated_units" => "31.0", "amount_cents" => units * 100)
      end
    end

    context "when a later event has already been received" do
      let(:events_after_rate_change) { [*super(), [query_at + 1.day, 31]] }

      it "projects the observed balance without counting the future event" do
        expect(current_usage.slice(:units, :events_count, :amount_cents))
          .to eq(units: "47.0", events_count: 2, amount_cents: 15 * 100 + 32 * 200)
        expect(daily_usage.slice("units", "events_count", "total_aggregated_units"))
          .to eq("units" => "47.0", "events_count" => 2, "total_aggregated_units" => "62.0")
      end
    end
  end

  def record_event(at, value, properties = {})
    travel_to(at) do
      create_event({code: metric.code, external_contract_id: contract.external_id, timestamp: at.to_i,
                    properties: {value:, **event_properties, **properties}})
    end
  end

  def add_rate
    travel_to(rate_created_at) do
      api_call do
        post_with_token(organization, "/api/v2/rate_cards/#{card.code}/rates", {rate: {
          code: "new", effective_from: switch.iso8601, billing_interval_unit: "month", rate_model: "standard",
          rate_properties: {amount: "2"}
        }})
      end

      # REST no longer writes pricing group keys, but billing still uses stored keys.
      rate = card.rates.find_by!(code: "new")
      rate.update!(rate_properties: rate.rate_properties.merge("pricing_group_keys" => pricing_group_keys))
    end
  end

  def current_usage
    travel_to(query_at) do
      get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage", {apply_taxes: false})
      expect(response).to have_http_status(:ok)
      json.fetch(:current_usage).fetch(:rate_cards).sole
    end
  end

  def daily_usage
    travel_to(query_at + 5.minutes) do
      DailyUsages::ComputeContractJob.perform_now(contract, timestamp: Time.current)
      contract.daily_usages.where(usage_date: query_at.to_date - 1.day).sole.usage.fetch("charges_usage").sole
    end
  end

  def invoice_fees
    travel_to(close) do
      clock_job { BillingOperations::ScheduleJob.perform_now(customer.id) }
      customer.invoices.reload.sole.fees.order(Arel.sql("properties->>'from_datetime'"))
    end
  end
end
