# frozen_string_literal: true

require "rails_helper"

describe "Contract wallet billing cycle credit allocations granted by the clock" do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil) }
  let(:credit_allocation) { CatalogWalletCreditAllocation.where(organization:).find_by!(code: "monthly-grant") }
  let(:january) { Time.zone.parse("2027-01-01") }
  let(:billing_cycles) { nil }

  around do |example|
    travel_to(Time.zone.parse("2026-12-31 12:00:00"))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "grants-customer", timezone: "UTC", currency: "USD"})
    create_metric({name: "Grants usage", code: "grants-usage", aggregation_type: "sum_agg", field_name: "quantity"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "Grants usage", code: "grants-product", product_type: "metered", billable_metric_code: "grants-usage"
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "grants-card", code: "grants-card", product_code: "grants-product", currency: "USD", proration: false,
        billing_timing: "arrears",
        rates: [{code: "r1", effective_from: january.iso8601, rate_model: "standard",
                 billing_interval_unit: "month", rate_properties: {amount: "1"}}]
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "grants-plan", code: "grants-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/grants-plan/applied_rate_cards", {applied_rate_card: {rate_card_code: "grants-card"}})
    end

    travel_to(january + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "grants-contract", code: "default", external_customer_id: "grants-customer",
          plan_code: "grants-plan", started_at: january.iso8601
        }})
      end
      api_call do
        post_with_token(organization, "/api/v2/contracts/grants-contract/wallets", {contract_wallet: {
          code: "grants", name: "Grants", currency: "USD", priority: 10
        }})
      end

      # Stand-ins until the credit allocation API and the activation hook exist: the factory creates the
      # credit allocation and the recompute sets its first next_grant_at.
      allocation = create(
        :catalog_wallet_credit_allocation,
        organization:,
        catalog_wallet: CatalogWallet.where(organization:).find_by!(code: "grants"),
        product: organization.products.find_by!(code: "grants-product"),
        code: "monthly-grant",
        credit_amount_cents: 10_000,
        billing_cycles:
      )
      CatalogWalletCreditAllocations::RecomputeNextGrantAtService.call!(credit_allocation: allocation)
    end
  end

  def tick(at)
    travel_to(at) { perform_credit_allocation_grants }
  end

  def wallet_json
    api_call { get_with_token(organization, "/api/v2/contracts/grants-contract/wallets/grants") }
    json[:contract_wallet]
  end

  def transactions_json
    api_call { get_with_token(organization, "/api/v2/contracts/grants-contract/wallets/grants/transactions") }
    json[:wallet_transactions]
  end

  def grant_entry
    {
      direction: "inbound", status: "settled", reason: "credit_allocation", allocation_type: "billing_cycle",
      credit_allocation_code: "monthly-grant", credit_amount_cents: 10_000
    }
  end

  it "grants every missed billing cycle once, then the next cycle when it starts" do
    expect(credit_allocation.next_grant_at).to eq(january)

    tick(Time.zone.parse("2027-03-15 00:12"))

    expect(transactions_json.map { it.slice(*grant_entry.keys) }).to eq([grant_entry] * 3)
    expect(wallet_json[:balance_cents]).to eq(3 * 10_000)

    tick(Time.zone.parse("2027-03-15 13:12"))

    expect(transactions_json.size).to eq(3)
    expect(wallet_json[:balance_cents]).to eq(3 * 10_000)

    tick(Time.zone.parse("2027-04-01 00:12"))

    expect(transactions_json.map { it.slice(*grant_entry.keys) }).to eq([grant_entry] * 4)
    expect(wallet_json[:balance_cents]).to eq(4 * 10_000)
  end

  context "with two billing cycles" do
    let(:billing_cycles) { 2 }

    it "stops granting after the second cycle" do
      tick(Time.zone.parse("2027-03-15 00:12"))

      expect(transactions_json.map { it.slice(*grant_entry.keys) }).to eq([grant_entry] * 2)
      expect(wallet_json[:balance_cents]).to eq(2 * 10_000)

      tick(Time.zone.parse("2027-04-01 00:12"))

      expect(transactions_json.size).to eq(2)
      expect(wallet_json[:balance_cents]).to eq(2 * 10_000)
    end
  end

  context "with the contract terminated" do
    it "grants nothing after the termination" do
      tick(Time.zone.parse("2027-04-01 00:12"))
      travel_to(Time.zone.parse("2027-04-10 12:00")) do
        api_call { delete_with_token(organization, "/api/v2/contracts/grants-contract") }
      end

      tick(Time.zone.parse("2027-05-15 00:12"))

      expect(transactions_json.map { it.slice(*grant_entry.keys) }).to eq([grant_entry] * 4)
      expect(wallet_json[:balance_cents]).to eq(4 * 10_000)
    end
  end
end
