# frozen_string_literal: true

require "rails_helper"

# An active contract takes no rate card, so a contract without a plan waits for its first one, even past its start.
describe "A standalone contract waits for its first rate card" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:product) { create(:product, :fixed, organization:) }
  let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "EUR", proration: false) }
  let(:contract) { organization.contracts.find_by!(external_id: "standalone") }

  before do
    stub_pdf_generation
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-01-01"),
      rate_model: "standard", rate_properties: {"amount" => "10"}, billing_interval_count: 1, billing_interval_unit: "month")
    create_contract
  end

  around { |example| travel_to(Time.zone.parse("2026-01-10 09:00:00")) { example.run } }

  def create_contract(**params)
    post_with_token(organization, "/api/v2/contracts", {contract: {
      external_customer_id: customer.external_id, external_id: "standalone", code: "initial", started_at: "2026-01-15T00:00:00Z", **params
    }})
    expect(response).to have_http_status(:success)
  end

  def apply_rate_card
    post_with_token(organization, "/api/v2/contracts/standalone/applied_rate_cards",
      {applied_rate_card: {rate_card_code: rate_card.code, units: 5}})
    expect(response).to have_http_status(:success)
  end

  def run_clocks(time)
    travel_to(Time.zone.parse(time))
    perform_enqueued_jobs do
      Clock::ActivateContractsJob.perform_now
      Clock::TerminateEndedContractsJob.perform_now
      Clock::ScheduleBillingOperationsJob.perform_now
      Clock::ProcessBillingOperationsJob.perform_now
    end
  end

  it "stays pending past its start, then bills from that start once it has a card" do
    run_clocks("2026-01-15 00:10:00")
    expect(contract).to be_pending

    travel_to(Time.zone.parse("2026-01-20 09:00:00"))
    apply_rate_card
    run_clocks("2026-01-20 09:05:00")

    expect(contract.reload).to be_active
    # 5 units * 10 EUR
    invoice = Invoice.where(customer:).sole
    expect(invoice).to have_attributes(status: "finalized", total_amount_cents: 5_000)
    expect(invoice.fees.sole.properties["from_datetime"].to_time).to eq(Time.zone.parse("2026-01-15"))
  end

  it "stays pending when its only card is removed before the start" do
    apply_rate_card
    delete_with_token(organization, "/api/v2/contracts/standalone/applied_rate_cards/#{rate_card.code}")
    expect(response).to have_http_status(:success)

    run_clocks("2026-01-15 00:10:00")

    expect(contract).to be_pending
    expect(Invoice.where(customer:)).to be_empty
  end

  it "is canceled when its end passes without a card, which frees its external id" do
    put_with_token(organization, "/api/v2/contracts/standalone", {contract: {ended_at: "2026-02-01T00:00:00Z"}})
    expect(response).to have_http_status(:success)

    run_clocks("2026-01-31 23:55:00")
    expect(contract).to be_pending

    run_clocks("2026-02-01 00:05:00")
    expect(contract.reload).to have_attributes(status: "canceled", canceled_at: Time.zone.parse("2026-02-01"))
    expect(Invoice.where(customer:)).to be_empty

    create_contract(code: "next", started_at: "2026-02-15T00:00:00Z")
    expect(organization.contracts.pending.sole.code).to eq("next")
  end
end
