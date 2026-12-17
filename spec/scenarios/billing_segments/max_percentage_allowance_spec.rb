# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Percentage allowances for Max across a monthly rate change" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
  let(:metric) { create(:max_billable_metric, organization:, field_name: "value") }
  let(:product) { create(:product, :standalone, organization:, billable_metric: metric) }
  let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD", billing_timing: "arrears", proration: false) }
  let(:plan) { create(:catalog_plan, organization:, currency: "USD") if origin == "plan" }
  let(:contract_path) { "/api/v2/contracts/max-usage" }
  let(:start) { Time.utc(2027, 1, 1) }
  let(:first_event_at) { Time.utc(2027, 1, 9) }
  let(:switch) { Time.utc(2027, 1, 16) }
  let(:close) { Time.utc(2027, 2, 1) }
  let(:second_event_at) { Time.utc(2027, 1, 20) }
  let(:allowance) { "5" }
  let(:transaction_limits) { {} }
  let(:free_units) { 5 }
  let(:free_events) { 0 }

  around do |example|
    travel_to(start - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create(:rate_card_rate, organization:, rate_card:, code: "first", effective_from: start,
      rate_model: "standard", rate_properties: {amount: "1"})
    create(:rate_card_rate, organization:, rate_card:, code: "second", effective_from: switch,
      rate_model: "percentage", rate_properties: {rate: "10", fixed_amount: "2", free_units_per_total_aggregation: allowance, **transaction_limits}.compact)

    if plan
      api_call do
        post_with_token(organization, "/api/v2/plans/#{plan.code}/applied_rate_cards", {
          applied_rate_card: {rate_card_code: rate_card.code}
        })
      end
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        code: "max-usage", external_id: "max-usage", external_customer_id: customer.external_id,
        plan_code: plan&.code, status: "draft", started_at: start.iso8601
      }.compact})
    end
    api_call do
      if plan
        put_with_token(organization, "#{contract_path}/applied_rate_cards/#{rate_card.code}", {applied_rate_card: {billing_scope:}})
      else
        post_with_token(organization, "#{contract_path}/applied_rate_cards", {applied_rate_card: {rate_card_code: rate_card.code, billing_scope:}})
      end
    end
    api_call { post_with_token(organization, "#{contract_path}/publish") }
    travel_to(start) { clock_job { Clock::ActivateContractsJob.perform_now } }
  end

  shared_examples "bills the allowance against the selected maximum" do
    it "applies the allowance to usage and the fee without changing the prior charge" do
      record_usage(first_event_at, 10)
      bill_at(switch)

      expect(invoices.pluck(:total_amount_cents)).to eq(segment_scope? ? [10 * 100] : [])
      first_fee = invoices.sole.fees.sole if segment_scope?
      first_fee_snapshot = first_fee&.attributes

      record_usage(second_event_at, 6)

      # Cycle scope prices the carried $10 maximum; segment scope prices the local $6 maximum.
      units = segment_scope? ? 6 : 10
      paid_units = units - free_units
      paid_events = 1 - free_events
      percentage_cents = paid_units * 10
      percentage_amount = BigDecimal(percentage_cents) / 100
      fixed_amount = paid_events * 2
      second_cents = percentage_cents + fixed_amount * 100
      old_usage = segment_scope? ? [] : [["10.0", 10 * 100, 1]]
      expect(current_usage).to eq(old_usage + [["#{units}.0", second_cents, 1]])

      bill_at(close)
      expect(invoices.pluck(:total_amount_cents)).to eq(segment_scope? ? [10 * 100, second_cents] : [10 * 100 + second_cents])
      january_fees = fees
      expect(january_fees.map { |fee| [fee.rate_card_rate.code, fee.units, fee.amount_cents, fee.events_count, coverage(fee)] }).to eq([
        ["first", 10, 10 * 100, 1, [start.iso8601(6), BillingSegment.inclusive_end(switch).utc.iso8601(6)]],
        ["second", units, second_cents, 1, [switch.iso8601(6), BillingSegment.inclusive_end(close).utc.iso8601(6)]]
      ])
      expect(january_fees.last.amount_details).to eq(
        "units" => "#{units}.0",
        "free_units" => "#{free_units}.0",
        "free_events" => free_events,
        "paid_units" => "#{paid_units}.0",
        "rate" => "10.0",
        "per_unit_total_amount" => percentage_amount.to_s,
        "paid_events" => paid_events,
        "fixed_fee_unit_amount" => "#{fixed_amount}.0",
        "fixed_fee_total_amount" => "#{fixed_amount}.0",
        "min_max_adjustment_total_amount" => "0.0"
      )
      expect(first_fee.reload.attributes).to eq(first_fee_snapshot) if first_fee
      expect { bill_at(close) }.not_to change { [invoices.ids, fees.map(&:id)] }
    end
  end

  %w[plan direct].product(%w[cycle segment]).each do |attachment, scope|
    context "with #{attachment} attachment and #{scope} billing" do
      let(:origin) { attachment }
      let(:billing_scope) { scope }

      include_examples "bills the allowance against the selected maximum"

      context "without a monetary allowance" do
        let(:allowance) { nil }
        let(:free_units) { 0 }

        include_examples "bills the allowance against the selected maximum"
      end

      if scope == "segment"
        context "when the allowance equals the local maximum" do
          let(:allowance) { "6" }
          let(:free_units) { 6 }

          include_examples "bills the allowance against the selected maximum"
        end

        context "when the allowance exceeds the local maximum" do
          let(:allowance) { "7" }
          let(:free_units) { 6 }
          let(:free_events) { 1 }

          include_examples "bills the allowance against the selected maximum"
        end

        context "with non-binding transaction limits", :premium do
          let(:transaction_limits) { {per_transaction_min_amount: "0.01", per_transaction_max_amount: "10"} }

          it "still bills the local maximum less the allowance, plus the fixed fee" do
            record_usage(first_event_at, 10)
            bill_at(switch)
            record_usage(second_event_at, 6)
            bill_at(close)

            expect(invoices.pluck(:total_amount_cents)).to eq([10 * 100, (6 - 5) * 10 + 2 * 100])
          end
        end
      end
    end
  end

  def record_usage(at, value)
    travel_to(at) do
      create_event({code: metric.code, external_contract_id: "max-usage", timestamp: at.to_i, properties: {value:}})
    end
  end

  def current_usage
    travel_to(second_event_at + 1.day) do
      usage = api_call { get_with_token(organization, "#{contract_path}/current_usage", {apply_taxes: false}) }
      usage.fetch(:current_usage).fetch(:rate_cards).sole.fetch(:segments).pluck(:units, :amount_cents, :events_count)
    end
  end

  def bill_at(at)
    travel_to(at + 5.minutes) { clock_job { BillingOperations::ScheduleJob.perform_now(customer.id) } }
  end

  def invoices
    customer.invoices.order(:created_at, :id)
  end

  def fees
    invoices.flat_map { |invoice| invoice.fees.order(Arel.sql("properties->>'from_datetime'")) }
  end

  def coverage(fee)
    fee.properties.values_at("from_datetime", "to_datetime")
  end

  def segment_scope?
    billing_scope == "segment"
  end
end
