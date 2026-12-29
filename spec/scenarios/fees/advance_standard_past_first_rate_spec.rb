# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Advance standard pricing with a past or default-dated first rate" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "standard-customer") }
  let(:billable_metric) { organization.billable_metrics.find_by!(code: "standard-usage") }
  let(:contract) { organization.contracts.find_by!(external_id: "advance-standard-contract") }
  let(:rate_card) { organization.rate_cards.find_by!(code: "standard-card") }
  let(:first_rate) { rate_card.rates.find_by!(code: "r1") }
  let(:contract_started_at) { Time.zone.parse("2026-12-07 00:00:00") }
  let(:cycle_ended_at) { Time.zone.parse("2027-01-07 00:00:00") }
  let(:rate_added_at) { Time.zone.parse("2026-12-07 10:00:00") }
  let(:rate_params) do
    {code: "r1", rate_model: "standard", billing_interval_unit: "month", rate_properties: {amount: "1"}}
  end
  let(:contract_fees) { Fee.where(contract:, fee_type: :product).order(:created_at).to_a }

  around do |example|
    travel_to(Time.zone.parse("2026-12-06 12:00:00"))
    example.run
  ensure
    travel_back
  end

  before do
    create_or_update_customer({external_id: "standard-customer", name: "Standard customer", timezone: "UTC", currency: "USD"})
    create_metric({name: "Standard usage", code: "standard-usage", aggregation_type: "sum_agg", field_name: "quantity"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "Standard usage", code: "standard-product", product_type: "metered", billable_metric_code: billable_metric.code
      }})
    end

    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Advance standard", code: "standard-card", product_code: "standard-product", currency: "USD",
        billing_timing: "advance", proration: false, display_on_invoice: true
      }})
    end

    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Standard plan", code: "standard-plan", currency: "USD"}})
    end

    api_call do
      post_with_token(organization, "/api/v2/plans/standard-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "standard-card"}
      })
    end
  end

  def create_first_rate(params, raise_on_error: true)
    travel_to(rate_added_at) do
      api_call(perform_jobs: false, raise_on_error:) do
        post_with_token(organization, "/api/v2/rate_cards/standard-card/rates", {rate: params})
      end
      [response.status, json]
    end
  end

  def create_contract
    travel_to(contract_started_at + 12.hours) do
      api_call(perform_jobs: false) do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "advance-standard-contract",
          code: "default",
          external_customer_id: customer.external_id,
          plan_code: "standard-plan",
          started_at: contract_started_at.iso8601
        }})
      end
    end
  end

  def send_event
    travel_to(Time.zone.parse("2026-12-08 12:00:00")) do
      create_event({
        external_contract_id: contract.external_id,
        code: billable_metric.code,
        timestamp: Time.zone.parse("2026-12-08 12:00:00").utc.strftime("%s.%6N"),
        properties: {"quantity" => 10}
      }, perform_jobs: false)
      # Processing a stored segment is a separate lifecycle from event-time invoicing.
      perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob])
    end
  end

  shared_examples "a first rate billed only from the contract start" do |stored_effective_from|
    it "stores the rate date and bills one fee from the contract start" do
      status, = create_first_rate(rate_params)
      create_contract
      send_event

      expect(status).to eq(200)
      expect(first_rate.effective_from).to eq(Time.zone.parse(stored_effective_from))
      # 10 units x 1 USD = 1_000 cents
      expect(contract_fees.map { |fee| [fee.rate_card_rate, fee.amount_cents, fee.units] }).to eq([[first_rate, 1_000, 10]])
      expect(contract_fees.sole.properties).to include(
        "from_datetime" => contract_started_at.iso8601(6),
        "to_datetime" => BillingSegment.inclusive_end(cycle_ended_at).iso8601(6)
      )
      expect(contract_fees.select { |fee| Time.zone.parse(fee.properties["from_datetime"]) < contract_started_at }).to eq([])
      # A catch-up operation planned before the contract start would never become a fee here (ProcessJob is skipped).
      expect(BillingOperation.where(customer:).where("coverage_started_at < ?", contract_started_at)).to eq([])
      expect(contract_fees.sole.invoice).to be_finalized
      expect(Invoice.where(customer:, invoice_type: :contract).count).to eq(1)
    end
  end

  context "when the first rate has no effective date" do
    it_behaves_like "a first rate billed only from the contract start", "1970-01-01T00:00:00Z"
  end

  context "when the first rate is effective at a past date" do
    let(:rate_params) { super().merge(effective_from: "2026-01-01T00:00:00Z") }

    it_behaves_like "a first rate billed only from the contract start", "2026-01-01T00:00:00Z"
  end

  context "when the empty card is attached to a contract before its first rate" do
    let(:rate_params) { super().merge(effective_from: "2026-01-01T00:00:00Z") }

    it "rejects the past first rate and creates no invoice" do
      create_contract
      status, body = create_first_rate(rate_params, raise_on_error: false)
      travel_to(Time.zone.parse("2026-12-08 12:00:00")) { perform_all_enqueued_jobs }

      expect(status).to eq(422)
      expect(body[:details]).to eq([{code: "must_not_be_before_today", field: "effective_from", meta: {}}])
      expect(rate_card.rates.count).to eq(0)
      expect(Invoice.where(customer:, invoice_type: :contract).count).to eq(0)
    end
  end
end
