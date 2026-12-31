# frozen_string_literal: true

require "rails_helper"

# The customer's currency is only a default: a standalone contract bills in the one stored when it was
# created, whatever the customer's becomes before its first invoice.
describe "A standalone contract bills in its own currency" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:rate_cards) { %w[USD EUR].index_with { priced_rate_card(it) } }
  let(:contract) { organization.contracts.find_by!(external_id: "standalone") }

  before { stub_pdf_generation }

  around { |example| travel_to(Time.zone.parse("2026-01-10 09:00:00")) { example.run } }

  def priced_rate_card(currency)
    create(:rate_card, :advance, organization:, currency:, proration: false, product: create(:product, :fixed, organization:)).tap do |rate_card|
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-01-01"),
        rate_model: "standard", rate_properties: {"amount" => "10"}, billing_interval_count: 1, billing_interval_unit: "month")
    end
  end

  def create_contract(**params)
    post_with_token(organization, "/api/v2/contracts", {contract: {
      external_customer_id: customer.external_id, external_id: "standalone", code: "initial", started_at: "2026-01-15T00:00:00Z", **params
    }})
    expect(response).to have_http_status(:success)
  end

  def apply_rate_card(currency)
    post_with_token(organization, "/api/v2/contracts/standalone/applied_rate_cards",
      {applied_rate_card: {rate_card_code: rate_cards.fetch(currency).code, units: 5}})
  end

  def update_customer_currency(currency)
    put_with_token(organization, "/api/v2/customers/#{customer.external_id}", {customer: {currency:}})
    expect(customer.reload.currency).to eq(currency)
  end

  def start_contract
    travel_to(Time.zone.parse("2026-01-15 00:10:00"))
    perform_enqueued_jobs do
      Clock::ActivateContractsJob.perform_now
      Clock::ScheduleBillingOperationsJob.perform_now
      Clock::ProcessBillingOperationsJob.perform_now
    end
  end

  it "bills a EUR customer in USD and accepts only USD rate cards" do
    create_contract(currency: "USD")

    apply_rate_card("EUR")
    expect(json[:details]).to eq([{code: "currency_does_not_match", field: "currency", meta: {}}])
    apply_rate_card("USD")
    expect(response).to have_http_status(:success)

    start_contract

    expect(contract).to be_active
    # 5 units * 10 USD
    expect(Invoice.where(customer:).sole).to have_attributes(status: "finalized", currency: "USD", total_amount_cents: 5_000)
  end

  it "keeps billing in EUR once its customer moves to USD" do
    create_contract
    update_customer_currency("USD")

    apply_rate_card("EUR")
    expect(response).to have_http_status(:success)
    start_contract

    expect(contract.currency).to eq("EUR")
    # 5 units * 10 EUR
    expect(Invoice.where(customer:).sole).to have_attributes(status: "finalized", currency: "EUR", total_amount_cents: 5_000)
  end
end
