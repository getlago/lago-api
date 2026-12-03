# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Recurring metered current usage across a rate change" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog", *snapshot_flags], webhook_url: nil) }
  let(:snapshot_flags) { [] }
  let(:expected_march_snapshot_rows) { [] }
  let(:march_snapshot_rows) { ContractRecurringAggregationSnapshot.where(organization:).pluck(:units, :events_count) }
  let(:customer) { organization.customers.find_by!(external_id: "usage-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "usage-contract") }
  let(:pricing_group_keys) { [] }
  let(:new_pricing_group_keys) { pricing_group_keys }
  let(:event_properties) { {} }
  let(:march_start) { Time.utc(2027, 3, 1) }
  let(:april_start) { Time.utc(2027, 4, 1) }
  let(:rate_change_at) { Time.utc(2027, 4, 15) }
  let(:april_end) { Time.utc(2027, 5, 1) }

  around do |example|
    travel_to(march_start - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "usage-customer", timezone: "UTC", currency: "USD"})
    create_metric({name: "Usage", code: "usage", aggregation_type: "sum_agg", field_name: "quantity", recurring: true})
    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "Usage", code: "usage", product_type: "metered", billable_metric_code: "usage"
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Usage", code: "usage", product_code: "usage", currency: "USD",
        billing_timing: "arrears", proration: false, rates: [monthly_rate("old", march_start, "1")]
      }})
    end
    # REST no longer writes pricing group keys, but billing still uses stored keys.
    old_rate = organization.rate_cards.find_by!(code: "usage").rates.find_by!(code: "old")
    old_rate.update!(rate_properties: old_rate.rate_properties.merge("pricing_group_keys" => pricing_group_keys))

    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Plan", code: "usage-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/usage-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "usage", units: 1}
      })
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        code: "usage-contract", external_id: "usage-contract", external_customer_id: customer.external_id,
        plan_code: "usage-plan", started_at: march_start.iso8601
      }})
    end
    travel_to(march_start + 5.minutes) { clock_job { Clock::ActivateContractsJob.perform_now } }

    [3, 10, 17, 24].each { |day| record_usage(Time.utc(2027, 3, day, 12), 4) }
    bill_at(april_start)
    [3, 7].each { |day| record_usage(Time.utc(2027, 4, day, 12), 6) }

    travel_to(Time.utc(2027, 4, 8)) do
      api_call do
        post_with_token(organization, "/api/v2/rate_cards/usage/rates", {rate: monthly_rate("new", rate_change_at, "2")})
      end
      new_rate = organization.rate_cards.find_by!(code: "usage").rates.find_by!(code: "new")
      new_rate.update!(rate_properties: new_rate.rate_properties.merge("pricing_group_keys" => new_pricing_group_keys))
    end
  end

  shared_examples "a recurring balance across a rate change" do
    it "keeps the running balance before the scheduled rate takes effect" do
      expect(march_snapshot_rows).to eq(expected_march_snapshot_rows)
      card = current_usage_at(Time.utc(2027, 4, 10)).fetch(:rate_cards).sole

      # Four March events at 4 units and two April events at 6 units, all at $1.
      expect(card.slice(:units, :events_count, :amount_cents)).to eq(units: "28.0", events_count: 6, amount_cents: 28 * 100)
    end

    it "reports the running balance once and invoices each segment at its own rate" do
      expect(march_snapshot_rows).to eq(expected_march_snapshot_rows)
      record_usage(Time.utc(2027, 4, 20, 12), 4)
      usage = current_usage_at(Time.utc(2027, 4, 25))
      card = usage.fetch(:rate_cards).sole

      # The old segment closes at 28 units; one more 4-unit event brings the new segment to 32 units.
      expect(card.slice(:units, :events_count, :amount_cents)).to eq(units: "32.0", events_count: 7, amount_cents: 28 * 100 + 32 * 200)
      expect(card.fetch(:segments).pluck(:units, :events_count, :amount_cents)).to eq([
        ["28.0", 6, 28 * 100], ["32.0", 7, 32 * 200]
      ])
      expect(usage.fetch(:total_amount_cents)).to eq(28 * 100 + 32 * 200)

      daily_usage = record_daily_usage
      expect(daily_usage.usage.fetch("charges_usage").sole.slice("units", "events_count", "amount_cents"))
        .to eq("units" => "32.0", "events_count" => 7, "amount_cents" => 28 * 100 + 32 * 200)

      invoice = bill_at(april_end)
      expect(invoice.fees.order(Arel.sql("properties->>'from_datetime'")).pluck(:units, :events_count, :amount_cents)).to eq([
        [28, 6, 28 * 100], [32, 7, 32 * 200]
      ])
      expect(invoice.total_amount_cents).to eq(28 * 100 + 32 * 200)
    end

    it "keeps a zero balance after a decrease without restoring the previous slice" do
      record_usage(Time.utc(2027, 4, 20, 12), -28)
      card = current_usage_at(Time.utc(2027, 4, 25)).fetch(:rate_cards).sole

      expect(card.slice(:units, :events_count, :amount_cents)).to eq(units: "0.0", events_count: 7, amount_cents: 28 * 100)
      expect(record_daily_usage.usage.fetch("charges_usage").sole.slice("units", "events_count", "amount_cents"))
        .to eq("units" => "0.0", "events_count" => 7, "amount_cents" => 28 * 100)
    end

    it "retains the running balance when the second slice has no new events" do
      card = current_usage_at(Time.utc(2027, 4, 25)).fetch(:rate_cards).sole

      expect(card.slice(:units, :events_count, :amount_cents)).to eq(units: "28.0", events_count: 6, amount_cents: 28 * 100 + 28 * 200)
    end

    it "diffs closing quantities across the rate change and records zero when activity is unchanged" do
      record_daily_usage(at: Time.utc(2027, 4, 15, 0, 5))
      record_usage(Time.utc(2027, 4, 20, 12), 4)

      after_change = record_daily_usage(at: Time.utc(2027, 4, 21, 0, 5))
      expect(after_change.usage_diff.fetch("charges_usage").sole.slice("units", "events_count", "amount_cents"))
        .to eq("units" => "4.0", "events_count" => 1, "amount_cents" => 32 * 200) # 32 - 28 units; the new rate prices the closing 32.

      unchanged = record_daily_usage(at: Time.utc(2027, 4, 22, 0, 5))
      expect(unchanged.usage_diff.fetch("charges_usage").sole.slice("units", "events_count", "amount_cents"))
        .to eq("units" => "0.0", "events_count" => 0, "amount_cents" => 0)
    end

    context "with regional pricing" do
      let(:pricing_group_keys) { ["region"] }
      let(:event_properties) { {region: "EU"} }

      it "reports each region's closing balance while retaining both prices' amounts" do
        record_usage(Time.utc(2027, 4, 20, 12), 4, region: "US")
        card = current_usage_at(Time.utc(2027, 4, 25)).fetch(:rate_cards).sole

        expect(card.slice(:units, :events_count, :amount_cents)).to eq(units: "32.0", events_count: 7, amount_cents: 28 * 100 + 32 * 200)
        charge_usage = record_daily_usage.usage.fetch("charges_usage").sole
        expect(charge_usage.slice("units", "events_count", "amount_cents"))
          .to eq("units" => "32.0", "events_count" => 7, "amount_cents" => 28 * 100 + 32 * 200)
        expect(charge_usage.fetch("grouped_usage").map { |group| group.slice("grouped_by", "units", "events_count", "amount_cents") })
          .to match_array([
            {"grouped_by" => {"region" => "EU"}, "units" => "28.0", "events_count" => 6, "amount_cents" => 28 * 100 + 28 * 200},
            {"grouped_by" => {"region" => "US"}, "units" => "4.0", "events_count" => 1, "amount_cents" => 4 * 200}
          ])
      end

      context "when the new rate changes the grouping keys" do
        let(:new_pricing_group_keys) { ["zone"] }
        let(:event_properties) { {region: "EU", zone: "north"} }

        it "replaces the closing groups without carrying the earlier grouping into quantities" do
          record_usage(Time.utc(2027, 4, 20, 12), 4, region: "US", zone: "south")
          card = current_usage_at(Time.utc(2027, 4, 25)).fetch(:rate_cards).sole

          expect(card.slice(:units, :events_count, :amount_cents)).to eq(units: "32.0", events_count: 7, amount_cents: 28 * 100 + 32 * 200)
          groups = record_daily_usage.usage.fetch("charges_usage").sole.fetch("grouped_usage")
          expect(groups.map { |group| group.slice("grouped_by", "units", "events_count", "amount_cents") }).to match_array([
            {"grouped_by" => {"region" => "EU"}, "units" => "0.0", "events_count" => 0, "amount_cents" => 28 * 100},
            {"grouped_by" => {"zone" => "north"}, "units" => "28.0", "events_count" => 6, "amount_cents" => 28 * 200},
            {"grouped_by" => {"zone" => "south"}, "units" => "4.0", "events_count" => 1, "amount_cents" => 4 * 200}
          ])
        end
      end
    end
  end

  context "without recurring snapshots" do
    include_examples "a recurring balance across a rate change"
  end

  context "with recurring snapshot writes and reads" do
    let(:snapshot_flags) { %w[recurring_aggregation_snapshots persisted_recurring_values] }
    let(:expected_march_snapshot_rows) { [[4 * 4, 4]] } # Four March events at 4 units each.

    include_examples "a recurring balance across a rate change"
  end

  def monthly_rate(code, effective_from, amount)
    {
      code:, effective_from: effective_from.iso8601, rate_model: "standard",
      billing_interval_count: 1, billing_interval_unit: "month",
      rate_properties: {amount:}
    }
  end

  def record_usage(at, quantity, **properties)
    travel_to(at) do
      create_event({code: "usage", external_contract_id: "usage-contract", timestamp: at.to_i,
                    properties: {quantity:, **event_properties, **properties}})
    end
  end

  def current_usage_at(at)
    travel_to(at) do
      get_with_token(organization, "/api/v2/contracts/usage-contract/current_usage", {apply_taxes: false})
      expect(response).to have_http_status(:ok)
      json.fetch(:current_usage)
    end
  end

  def bill_at(at)
    travel_to(at + 5.minutes) do
      clock_job { Clock::ScheduleBillingOperationsJob.perform_now }
      customer.invoices.where(created_at: Time.current).sole
    end
  end

  def record_daily_usage(at: Time.utc(2027, 4, 26, 0, 5))
    travel_to(at) do
      DailyUsages::ComputeContractJob.perform_now(contract, timestamp: Time.current)
      contract.daily_usages.where(usage_date: at.in_time_zone(customer.applicable_timezone).to_date - 1.day).sole
    end
  end
end
