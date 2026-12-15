# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Cycle-end valuation for Max and Latest" do
  let(:clickhouse_events_store) { false }
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil, clickhouse_events_store:) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD", invoice_grace_period:) }
  let(:invoice_grace_period) { 0 }
  let(:start) { Time.utc(2027, 1, 1) }
  let(:switch) { Time.utc(2027, 1, 16) }
  let(:close) { Time.utc(2027, 2, 1) }
  let(:contract) { create(:contract, organization:, customer:, started_at: start) }
  let(:aggregation_type) { :max_agg }
  let(:metric) { create(:billable_metric, organization:, aggregation_type:, field_name: "value") }
  let(:card) { create(:rate_card, organization:, product: create(:product, organization:, billable_metric: metric), currency: "USD") }
  let(:billing_scope) { "cycle" }
  let(:pricing_group_keys) { [] }
  let(:new_model) { "standard" }
  let(:new_price) { {amount: "2"} }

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
    create(:contract_rate_card, organization:, contract:, rate_card: card, billing_scope:,
      effective_date: start.to_date, billing_anchor_date: start.to_date, next_billing_at: close)
    add_rate
  end

  shared_examples "an eventless closing rate" do
    it "switches valuation at midnight, then invoices only the closing rate" do
      record_event(start, 10)

      expect(current_usage(switch - 1.second).slice(:units, :events_count, :amount_cents))
        .to eq(units: "10.0", events_count: 1, amount_cents: 10 * 100)
      usage = current_usage(switch)
      expect(usage.slice(:units, :events_count, :amount_cents))
        .to eq(units: "10.0", events_count: 1, amount_cents: 10 * 200)
      expect(usage.fetch(:segments).pluck(:events_count, :amount_cents)).to eq([[0, 0], [1, 10 * 200]])

      bill_at(close)
      invoice = customer.invoices.sole
      expect(invoice).to have_attributes(status: "finalized", total_amount_cents: 10 * 200)
      expect(fee_values(invoice)).to eq([["new", 10, 10 * 200]])
    end
  end

  shared_examples "a timestamped Latest cutoff" do
    it "reads Latest at the requested hour, not by event receipt order" do
      record_event(start, 10)
      record_event(switch + 8.hours, 6)
      record_event(switch + 13.hours, 15, received_at: switch + 11.hours)
      record_event(switch + 4.hours, 8, received_at: switch + 11.hours + 5.minutes)
      record_event(switch - 1.hour, 90, received_at: switch + 11.hours + 10.minutes)

      # At noon the 08:00 value is latest. The 13:00 value is already stored but not yet applicable.
      before_future_event = current_usage(switch + 12.hours)
      expect(before_future_event.slice(:units, :events_count, :amount_cents))
        .to eq(units: "6.0", events_count: 4, amount_cents: 6 * 200)
      expect(before_future_event.fetch(:segments).pluck(:events_count)).to eq([0, 4])
      expect(current_usage(switch + 14.hours).slice(:units, :events_count, :amount_cents))
        .to eq(units: "15.0", events_count: 5, amount_cents: 15 * 200)

      bill_at(close)
      expect(fee_values(customer.invoices.sole)).to eq([["new", 15, 15 * 200]])
    end
  end

  include_examples "an eventless closing rate"

  it "keeps the larger old Max but prices it only at the new rate" do
    record_event(start, 10)
    record_event(switch + 1.hour, 6)

    expect(current_usage(switch + 2.hours).slice(:units, :events_count, :amount_cents))
      .to eq(units: "10.0", events_count: 2, amount_cents: 10 * 200)
    bill_at(close)
    expect(fee_values(customer.invoices.sole)).to eq([["new", 10, 10 * 200]])
  end

  context "when repeated pricing group keys become unique" do
    let(:pricing_group_keys) { %w[region region] }

    before do
      rate = card.rates.find_by!(code: "new")
      rate.update!(rate_properties: rate.rate_properties.merge("pricing_group_keys" => ["region"]))
    end

    it "keeps one run and prices the carried group only at the closing rate" do
      record_event(start, 10, region: "EU")

      expect(current_usage(switch + 1.hour).slice(:units, :events_count, :amount_cents))
        .to eq(units: "10.0", events_count: 1, amount_cents: 10 * 200)

      bill_at(close)
      invoice = customer.invoices.sole
      expect(fee_values(invoice)).to eq([["new", 10, 10 * 200]])
      expect(invoice.fees.sole.grouped_by).to eq("region" => "EU")
    end
  end

  it "uses a larger Max observed at the exact rate boundary" do
    record_event(start, 10)
    record_event(switch, 15)

    usage = current_usage(switch)
    expect(usage.slice(:units, :events_count, :amount_cents)).to eq(units: "15.0", events_count: 2, amount_cents: 15 * 200)
    expect(usage.fetch(:segments).pluck(:events_count)).to eq([0, 2])
    bill_at(close)
    expect(fee_values(customer.invoices.sole)).to eq([["new", 15, 15 * 200]])
  end

  it "keeps the same daily usage window without increasing units or events at the rate change" do
    record_event(start, 10)

    before_switch = daily_usage(switch.to_date - 1.day)
    after_switch = daily_usage(switch.to_date)
    expect(before_switch).to have_attributes(from_datetime: start, to_datetime: BillingSegment.inclusive_end(close))
    expect(after_switch).to have_attributes(from_datetime: before_switch.from_datetime, to_datetime: before_switch.to_datetime)
    expect(daily_quantities(before_switch.usage)).to eq("units" => "10.0", "events_count" => 1,
      "amount_cents" => 10 * 100, "total_aggregated_units" => "10.0")
    expect(daily_quantities(after_switch.usage)).to eq("units" => "10.0", "events_count" => 1,
      "amount_cents" => 10 * 200, "total_aggregated_units" => "10.0")
    expect(daily_quantities(after_switch.usage_diff).except("total_aggregated_units"))
      .to eq("units" => "0.0", "events_count" => 0, "amount_cents" => 10 * (200 - 100))
  end

  context "with Latest aggregation" do
    let(:aggregation_type) { :latest_agg }

    include_examples "an eventless closing rate"
    include_examples "a timestamped Latest cutoff"

    it "lets a lower Latest replace the older higher value" do
      record_event(start, 10)
      record_event(switch + 1.hour, 6)

      expect(current_usage(switch + 2.hours).slice(:units, :events_count, :amount_cents))
        .to eq(units: "6.0", events_count: 2, amount_cents: 6 * 200)
      bill_at(close)
      expect(fee_values(customer.invoices.sole)).to eq([["new", 6, 6 * 200]])
    end

    it "does not revert to the old value when Latest is explicitly zero" do
      record_event(start, 10)
      record_event(switch + 1.hour, 0)

      expect(current_usage(switch + 2.hours).slice(:units, :events_count, :amount_cents))
        .to eq(units: "0.0", events_count: 2, amount_cents: 0)
      expect(daily_quantities(daily_usage(switch.to_date).usage)).to eq("units" => "0.0", "events_count" => 2,
        "amount_cents" => 0, "total_aggregated_units" => "0.0")

      bill_at(close)
      expect(customer.invoices.sum(:total_amount_cents)).to eq(0)
      expect(customer.invoices.flat_map { |invoice| fee_values(invoice).map(&:first) }).not_to include("old")
    end

    context "with stored regional pricing" do
      let(:pricing_group_keys) { ["region"] }

      it "prices each region once, keeping the eventless region and clearing the explicit zero independently" do
        record_event(start, 10, region: "EU")
        record_event(start + 1.hour, 7, region: "US")
        record_event(switch, 0, region: "US")

        usage = current_usage(switch + 1.hour)
        expect(usage.slice(:units, :events_count, :amount_cents)).to eq(units: "10.0", events_count: 3, amount_cents: 10 * 200)
        expect(usage.fetch(:segments).pluck(:events_count, :amount_cents)).to eq([[0, 0], [3, 10 * 200]])
        daily = daily_usage(switch.to_date).usage.fetch("charges_usage").sole
        expect(daily.fetch("grouped_usage").pluck("grouped_by", "units", "events_count", "amount_cents")).to match_array([
          [{"region" => "EU"}, "10.0", 1, 10 * 200],
          [{"region" => "US"}, "0.0", 2, 0]
        ])

        bill_at(close)
        invoice = customer.invoices.sole
        expect(invoice.total_amount_cents).to eq(10 * 200)
        expect(invoice.fees.map { |fee| fee.rate_card_rate.code }.uniq).to eq(["new"])
        expect(invoice.fees.where.not(amount_cents: 0).pluck(:grouped_by, :units, :amount_cents)).to eq([[{"region" => "EU"}, 10, 10 * 200]])
      end
    end
  end

  context "with the ClickHouse event store", clickhouse: true do
    let(:clickhouse_events_store) { true }

    include_examples "an eventless closing rate"

    context "with Latest aggregation" do
      let(:aggregation_type) { :latest_agg }

      include_examples "a timestamped Latest cutoff"
    end
  end

  context "with segment billing" do
    let(:billing_scope) { "segment" }

    shared_examples "independent segment valuations" do
      it "bills at each segment's close without carrying the earlier segment's value" do
        record_event(start, 10)
        bill_at(switch)
        first_invoice = customer.invoices.sole
        expect(fee_values(first_invoice)).to eq([["old", 10, 10 * 100]])
        expect(current_usage(switch + 1.hour).slice(:units, :events_count, :amount_cents))
          .to eq(units: "0.0", events_count: 0, amount_cents: 0)

        record_event(switch + 2.hours, 6)
        bill_at(close)
        expect(fee_values(customer.invoices.where.not(id: first_invoice.id).sole)).to eq([["new", 6, 6 * 200]])
      end
    end

    include_examples "independent segment valuations"

    context "with Latest aggregation" do
      let(:aggregation_type) { :latest_agg }

      include_examples "independent segment valuations"
    end
  end

  context "when the closing rate changes to Package pricing" do
    let(:new_model) { "package" }
    let(:new_price) { {free_units: 2, package_size: 5, amount: "3"} }

    it "grants the closing allowance once and invoices only the resulting packages" do
      record_event(start, 10)

      # Ten units less two free units require ceil(8/5) packages at $3.
      expect(current_usage(switch + 1.hour).slice(:units, :amount_cents)).to eq(units: "10.0", amount_cents: 2 * 300)
      bill_at(close)
      expect(fee_values(customer.invoices.sole)).to eq([["new", 10, 2 * 300]])
    end
  end

  context "when the closing rate changes to Percentage pricing without a premium license" do
    let(:new_model) { "percentage" }
    let(:new_price) { {rate: "10"} }
    let(:closing_amount_cents) { 10 * 10 } # 10% of 10 units, in cents.

    before { allow(License).to receive(:premium?).and_return(false) }

    it "prices the run only at the closing rate when no transaction options are configured" do
      record_event(start, 10)

      usage = current_usage(switch + 1.hour)
      expect(usage.slice(:units, :events_count, :amount_cents))
        .to eq(units: "10.0", events_count: 1, amount_cents: closing_amount_cents)
      expect(usage.fetch(:segments).pluck(:events_count, :amount_cents)).to eq([[0, 0], [1, closing_amount_cents]])

      bill_at(close)
      invoice = customer.invoices.sole
      expect(invoice.total_amount_cents).to eq(closing_amount_cents)
      expect(fee_values(invoice)).to eq([["new", 10, closing_amount_cents]])
      expect(invoice.fees.sole.events_count).to eq(1)
    end

    context "with a stored transaction minimum" do
      let(:new_price) { super().merge(per_transaction_min_amount: "20") }

      it "prices each segment without applying the minimum or adding observations" do
        record_event(start, 10)
        old_amount_cents = 10 * 100

        usage = current_usage(switch + 1.hour)
        expect(usage.slice(:units, :events_count, :amount_cents))
          .to eq(units: "10.0", events_count: 1, amount_cents: old_amount_cents + closing_amount_cents)
        expect(usage.fetch(:segments).pluck(:units, :events_count, :amount_cents))
          .to eq([["10.0", 1, old_amount_cents], ["10.0", 0, closing_amount_cents]])

        bill_at(close)
        invoice = customer.invoices.sole
        expect(invoice.total_amount_cents).to eq(old_amount_cents + closing_amount_cents)
        expect(invoice.fees.map { |fee| [fee.rate_card_rate.code, fee.units, fee.events_count, fee.amount_cents] })
          .to match_array([["old", 10, 1, old_amount_cents], ["new", 10, 0, closing_amount_cents]])
      end
    end
  end

  context "with metric rounding" do
    let(:metric) do
      create(:max_billable_metric, organization:, field_name: "value", rounding_function: "ceil", rounding_precision: 0)
    end

    it "prices the rounded closing Max once" do
      record_event(start, "10.1")
      record_event(switch, "9.8")

      # ceil(max(10.1, 9.8)) is 11 units, charged at $2.
      expect(current_usage(switch + 1.hour).slice(:units, :amount_cents)).to eq(units: "11.0", amount_cents: 11 * 200)
      bill_at(close)
      expect(fee_values(customer.invoices.sole)).to eq([["new", 11, 11 * 200]])
    end
  end

  context "with a draft invoice", :premium do
    let(:invoice_grace_period) { 3 }

    it "revalues the single closing-rate fee on repeated refreshes after late old-segment usage" do
      record_event(start, 10)
      record_event(switch - 2.hours, 12, received_at: switch + 1.hour)
      expect(current_usage(switch + 2.hours).slice(:units, :events_count, :amount_cents))
        .to eq(units: "12.0", events_count: 2, amount_cents: 12 * 200)

      bill_at(close)
      invoice = customer.invoices.sole
      expect(invoice).to have_attributes(status: "draft", total_amount_cents: 12 * 200)
      expect(fee_values(invoice)).to eq([["new", 12, 12 * 200]])

      record_event(switch - 1.hour, 15, received_at: close + 1.hour)
      travel_to(close + 2.hours) do
        2.times do
          api_call { put_with_token(organization, "/api/v2/invoices/#{invoice.id}/refresh") }

          expect(invoice.reload).to have_attributes(status: "draft", total_amount_cents: 15 * 200)
          expect(fee_values(invoice)).to eq([["new", 15, 15 * 200]])
        end
      end
    end
  end

  def add_rate
    travel_to(switch - 1.day) do
      api_call do
        post_with_token(organization, "/api/v2/rate_cards/#{card.code}/rates", {rate: {
          code: "new", effective_from: switch.iso8601, billing_interval_unit: "month", rate_model: new_model,
          rate_properties: new_price
        }})
      end

      # REST no longer writes pricing group keys, but billing still uses stored keys.
      if pricing_group_keys.any?
        rate = card.rates.find_by!(code: "new")
        rate.update!(rate_properties: rate.rate_properties.merge("pricing_group_keys" => pricing_group_keys))
      end
    end
  end

  def record_event(at, value, received_at: at, **properties)
    travel_to(received_at) do
      params = {code: metric.code, external_contract_id: contract.external_id, timestamp: at.to_i, properties: {value:, **properties}}
      if clickhouse_events_store
        record_clickhouse_event(params, at, value)
      else
        create_event(params)
      end
    end
  end

  def record_clickhouse_event(params, timestamp, value)
    transaction_id = SecureRandom.uuid
    api_call { post_with_token(organization, "/api/v1/events", {event: params.merge(transaction_id:)}) }
    # Mirror event enrichment; the scenarios helper only enriches subscriptions.
    attributes = {
      organization_id: organization.id, code: params.fetch(:code), transaction_id:, timestamp:,
      properties: params.fetch(:properties), value: value.to_s, decimal_value: value.to_d, enriched_at: Time.current
    }
    if organization.product_events_pipeline?
      Clickhouse::ProductEventsEnriched.create!(**attributes, external_contract_id: contract.external_id)
    else
      Clickhouse::EventsEnriched.create!(**attributes, external_subscription_id: contract.external_id)
    end
  end

  def current_usage(at)
    travel_to(at) do
      get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage", {apply_taxes: false})
      expect(response).to have_http_status(:ok)
      json.fetch(:current_usage).fetch(:rate_cards).sole
    end
  end

  def daily_usage(usage_date)
    travel_to((usage_date + 1.day).in_time_zone(customer.applicable_timezone) + 5.minutes) do
      DailyUsages::ComputeContractJob.perform_now(contract, timestamp: Time.current)
      contract.daily_usages.where(usage_date:).sole
    end
  end

  def daily_quantities(payload)
    payload.fetch("charges_usage").sole.slice("units", "events_count", "amount_cents", "total_aggregated_units")
  end

  def bill_at(at)
    travel_to(at) { clock_job { BillingOperations::ScheduleJob.perform_now(customer.id) } }
    customer.invoices.reload
  end

  def fee_values(invoice)
    invoice.fees.map { |fee| [fee.rate_card_rate.code, fee.units, fee.amount_cents] }
  end
end
