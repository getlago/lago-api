# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Weighted percentage billing with transaction bounds", :premium do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "weighted-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "weighted-contract") }
  let(:started_at) { Time.utc(2026, 12, 2) }
  let(:switched_at) { Time.utc(2026, 12, 17) }
  let(:cycle_ended_at) { Time.utc(2027, 1, 2) }
  let(:transaction_bounds) { {per_transaction_min_amount: "2", per_transaction_max_amount: "5"} }
  let(:percentage_properties) { {rate: "2", fixed_amount: "1", **transaction_bounds} }
  let(:metric_rounding) { {} }
  let(:event_values) { ["50", "200"] }
  let(:event_times) { [switched_at, switched_at + 1.second] }
  let(:rates) do
    [
      {
        code: "standard", effective_from: started_at.iso8601, rate_model: "standard",
        rate_properties: {amount: "1"}, billing_interval_count: 1, billing_interval_unit: "month"
      },
      {
        code: "percentage", effective_from: switched_at.iso8601, rate_model: "percentage",
        rate_properties: percentage_properties, billing_interval_count: 1, billing_interval_unit: "month"
      }
    ]
  end
  let(:weighted_units) do
    # +50 lasts 16 days; +200 arrives one second later. Both use the full 31-day cycle.
    ((50.to_d * 16.days.to_i + 200.to_d * (16.days.to_i - 1)) / 31.days.to_i).ceil(20)
  end

  around do |example|
    travel_to(started_at + 5.minutes)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    api_call do
      post_with_token(organization, "/api/v2/billable_metrics", {billable_metric: {
        code: "weighted", name: "Weighted", aggregation_type: "weighted_sum_agg",
        recurring: true, field_name: "value", weighted_interval: "seconds", **metric_rounding
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        code: "weighted-product", name: "Weighted", product_type: "metered", billable_metric_code: "weighted"
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        code: "weighted-card", name: "Weighted", product_code: "weighted-product", currency: "USD",
        billing_timing: "arrears", proration: false, display_on_invoice: true, tax_codes: [], rates:
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/customers", {customer: {
        external_id: "weighted-customer", name: "Weighted customer", currency: "USD", timezone: "UTC", invoice_grace_period: 3
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        code: "weighted-contract", external_id: "weighted-contract", external_customer_id: "weighted-customer",
        status: "draft", started_at: started_at.iso8601, billing_anchor_date: started_at.to_date.iso8601
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts/weighted-contract/applied_rate_cards", {applied_rate_card: {
        rate_card_code: "weighted-card", billing_scope: "cycle", billing_anchor_date: started_at.to_date.iso8601
      }})
    end
    api_call { post_with_token(organization, "/api/v2/contracts/weighted-contract/publish") }
    api_call do
      post_with_token(organization, "/api/v2/events/batch", {events: [
        {
          transaction_id: "weighted-first", external_contract_id: "weighted-contract", code: "weighted",
          timestamp: event_times.first.to_i.to_s, properties: {value: event_values.first}
        },
        {
          transaction_id: "weighted-second", external_contract_id: "weighted-contract", code: "weighted",
          timestamp: event_times.last.to_i.to_s, properties: {value: event_values.last}
        }
      ]})
    end
  end

  it "bills an accepted weighted percentage rate with transaction bounds" do
    bill

    expect(invoice).to be_draft
    expect(percentage_fee.events_count).to eq(2)
    expect(percentage_fee.units.round(10)).to eq(weighted_units.round(10))
    # max($2, 50 * 16/31 * 2% + $1) + (200 * (16 days - 1 second)/31 days * 2% + $1).
    expect(percentage_fee.amount_cents).to eq(506)
    expect(invoice.total_amount_cents).to eq(506)
    expect(invoice.fees.joins(:rate_card_rate).where(rate_card_rates: {code: "standard"})).to be_empty
    expect(contract.applied_rate_cards.sole.billing_operations.completed.sole.invoice_id).to eq(invoice.id)
    expect { bill }.not_to change { customer.invoices.pluck(:id) }
  end

  it "projects weighted contributions to segment end without reading future events" do
    travel_to(switched_at) do
      expect(current_usage_totals).to eq([200, 1]) # max($2, 50 * 16/31 * 2% + $1).
    end
    travel_to(switched_at + 2.seconds) do
      expect(current_usage_totals).to eq([506, 2])
    end
  end

  context "with non-binding transaction bounds" do
    let(:transaction_bounds) { {per_transaction_min_amount: "0", per_transaction_max_amount: "100"} }

    it "preserves the unbounded weighted percentage amount" do
      bill

      # (50 * 16/31 + 200 * (16 days - 1 second)/31 days) * 2% + two $1 fees.
      expect(percentage_fee.amount_cents).to eq(458)
      expect(invoice.total_amount_cents).to eq(458)
    end
  end

  context "when the metric rounds weighted units down" do
    let(:metric_rounding) { {rounding_function: "floor", rounding_precision: 0} }
    let(:event_values) { ["1.2", "1.2"] }
    let(:transaction_bounds) { {per_transaction_min_amount: "1", per_transaction_max_amount: "100"} }
    let(:percentage_properties) { {rate: "100", fixed_amount: "0", **transaction_bounds} }

    it "keeps both transaction minima without inventing a negative opening balance" do
      travel_to(switched_at + 2.seconds) { expect(current_usage_totals).to eq([200, 2]) }
      bill

      # Each contribution is about 1.2 * 16/31 units; floor(about 1.2387) = 1, but both $1 minima apply.
      expect(percentage_fee).to have_attributes(units: 1, events_count: 2, amount_cents: 200)
      expect(invoice.total_amount_cents).to eq(200)
    end
  end

  context "with a decrease halfway through the cycle" do
    let(:switched_at) { started_at }
    let(:rates) { super().last(1) }
    let(:event_times) { [started_at, started_at + 31.days.to_i / 2] }
    let(:event_values) { ["100", "-100"] }
    let(:percentage_properties) { {rate: "2", fixed_amount: "0", **transaction_bounds} }

    [
      {name: "no transaction bounds", bounds: {}},
      {name: "a zero minimum", bounds: {per_transaction_min_amount: "0", per_transaction_max_amount: "100"}},
      {name: "a positive minimum", bounds: {per_transaction_min_amount: "2", per_transaction_max_amount: "100"}}
    ].each do |pricing|
      context "with #{pricing[:name]}" do
        let(:transaction_bounds) { pricing[:bounds] }

        it "retains the reduction in current usage and the invoice" do
          # 100 full-cycle units minus 100 * 15.5/31 = 50 weighted units; 50 * 2% = $1.
          travel_to(event_times.last + 1.second) { expect(current_usage_totals).to eq([100, 2]) }
          bill

          expect(percentage_fee).to have_attributes(units: 50, events_count: 2, amount_cents: 100)
          expect(invoice.total_amount_cents).to eq(100)
        end
      end
    end
  end

  context "with an eventless following cycle" do
    let(:transaction_bounds) { {per_transaction_min_amount: "2", per_transaction_max_amount: "3"} }

    it "prices the opening balance without a transaction bound or a fixed fee" do
      bill
      previous_invoice = invoice
      bill(at: Time.utc(2027, 2, 2))
      following_invoice = customer.invoices.where.not(id: previous_invoice.id).sole

      # 250 opening units * 2%, without events; not capped to the $3 transaction maximum.
      expect(following_invoice.total_amount_cents).to eq(500)
      expect(following_invoice.fees.sole).to have_attributes(units: 250, events_count: 0, amount_cents: 500)
    end
  end

  context "without transaction bounds" do
    let(:transaction_bounds) { {} }

    it "bills the weighted percentage and fixed fees" do
      bill

      expect(invoice).to be_draft
      expect(percentage_fee.events_count).to eq(2)
      # Store division precision can differ in the final decimal places.
      expect(percentage_fee.units.round(10)).to eq(weighted_units.round(10))
      # 129.032183... weighted units at 2%, plus two $1 event fees, rounded to cents.
      expect(invoice.total_amount_cents).to eq((weighted_units * 2 + 2 * 100).round)
    end
  end

  def bill(at: cycle_ended_at)
    travel_to(at + 5.minutes) { clock_job { BillingOperations::ScheduleJob.perform_now(customer.id) } }
  end

  def current_usage_totals
    usage = api_call { get_with_token(organization, "/api/v2/contracts/weighted-contract/current_usage", {apply_taxes: false}) }
    segments = usage.fetch(:current_usage).fetch(:rate_cards).sole.fetch(:segments)
    [segments.sum { it.fetch(:amount_cents) }, segments.sum { it.fetch(:events_count) }]
  end

  def invoice
    customer.invoices.sole
  end

  def percentage_fee
    invoice.fees.joins(:rate_card_rate).find_by!(rate_card_rates: {code: "percentage"})
  end
end
