# frozen_string_literal: true

require "rails_helper"

describe "Contract wallet billing cycle credit allocations granted by the clock" do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil) }
  let(:january) { Time.zone.parse("2027-01-01") }
  let(:billing_cycles) { nil }
  let(:instant_rate_card) { false }
  let(:allocation_on_unpriced_product) { false }
  let(:customer) { organization.customers.find_by!(external_id: "grants-customer") }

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

    if instant_rate_card
      create_metric({
        name: "Grants instant usage", code: "grants-instant-usage", aggregation_type: "sum_agg", field_name: "quantity"
      })
      api_call do
        post_with_token(organization, "/api/v2/products", {product: {
          name: "Grants instant usage", code: "grants-instant-product", product_type: "metered",
          billable_metric_code: "grants-instant-usage"
        }})
      end
      api_call do
        post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
          name: "grants-instant-card", code: "grants-instant-card", product_code: "grants-instant-product",
          currency: "USD", proration: false, billing_timing: "advance", display_on_invoice: true,
          rates: [{code: "r1", effective_from: january.iso8601, rate_model: "standard",
                   billing_interval_unit: "month", rate_properties: {amount: "1"}}]
        }})
      end
      api_call do
        post_with_token(organization, "/api/v2/plans/grants-plan/applied_rate_cards", {
          applied_rate_card: {rate_card_code: "grants-instant-card"}
        })
      end
    end

    api_call do
      post_with_token(organization, "/api/v2/plans/grants-plan/wallets", {plan_wallet: {
        code: "grants", name: "Grants", currency: "USD", priority: 10
      }})
    end

    if allocation_on_unpriced_product
      create_metric({name: "Grants late usage", code: "grants-late-usage", aggregation_type: "sum_agg", field_name: "quantity"})
      api_call do
        post_with_token(organization, "/api/v2/products", {product: {
          name: "Grants late usage", code: "grants-late-product", product_type: "metered", billable_metric_code: "grants-late-usage"
        }})
      end
      api_call do
        post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
          name: "grants-late-card", code: "grants-late-card", product_code: "grants-late-product", currency: "USD",
          proration: false, billing_timing: "arrears",
          rates: [{code: "r1", effective_from: january.iso8601, rate_model: "standard",
                   billing_interval_unit: "month", rate_properties: {amount: "1"}}]
        }})
      end
    end

    api_call do
      post_with_token(organization, "/api/v2/plans/grants-plan/wallets/grants/credit_allocations", {credit_allocation: {
        code: "monthly-grant", trigger: "billing_cycle", product_code: "grants-product", credit_amount: "100",
        priority: 50, billing_cycles:
      }})
    end
    if allocation_on_unpriced_product
      # The API refuses an allocation on a product the plan doesn't price yet.
      create(
        :plan_wallet_credit_allocation,
        organization:,
        plan_wallet: PlanWallet.where(organization:).find_by!(code: "grants"),
        product: organization.products.find_by!(code: "grants-late-product"),
        code: "late-grant",
        credit_amount_cents: 500
      )
    end

    travel_to(january + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "grants-contract", code: "default", external_customer_id: "grants-customer",
          plan_code: "grants-plan", started_at: january.iso8601
        }})
      end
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

  def granted_cycles
    CatalogWalletTransaction
      .where(catalog_wallet: CatalogWallet.where(organization:).sole, allocation_type: "billing_cycle")
      .order(:source_cycle_started_at)
      .pluck(:source_cycle_started_at)
  end

  def month_starts(months)
    months.map { Time.zone.local(2027, it, 1) }
  end

  def grant_entry
    {
      direction: "inbound", status: "settled", reason: "credit_allocation", allocation_type: "billing_cycle",
      credit_allocation_code: "monthly-grant", invoice_requires_successful_payment: nil, credit_amount_cents: 10_000
    }
  end

  it "grants the first cycle at activation, every missed cycle once, then the next cycle when it starts" do
    expect(transactions_json.map { it.slice(*grant_entry.keys) }).to eq([grant_entry])
    expect(wallet_json[:balance_cents]).to eq(10_000)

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

  # The plan prices no card for the allocation's product, so it grants once a card is added for it.
  context "with a card added after the contract's end, then the end extended" do
    let(:allocation_on_unpriced_product) { true }

    def update_contract(at, **params)
      travel_to(at) { api_call { put_with_token(organization, "/api/v2/contracts/grants-contract", {contract: params}) } }
    end

    def late_granted_cycles
      CatalogWalletTransaction.joins(:credit_allocation)
        .where(catalog_wallet_credit_allocations: {code: "late-grant"}, allocation_type: "billing_cycle")
        .order(:source_cycle_started_at)
        .pluck(:source_cycle_started_at)
    end

    it "grants from the card's start" do
      update_contract(Time.zone.parse("2027-01-10 12:00"), ended_at: "2027-02-14T23:59:00Z")
      travel_to(Time.zone.parse("2027-02-15 00:01")) do
        api_call do
          post_with_token(organization, "/api/v2/contracts/grants-contract/applied_rate_cards", {
            applied_rate_card: {rate_card_code: "grants-late-card", start_date: "2027-02-15"}
          })
        end
      end
      expect(late_granted_cycles).to eq([])

      update_contract(Time.zone.parse("2027-02-15 00:02"), ended_at: "2027-05-01T00:00:00Z")
      tick(Time.zone.parse("2027-03-01 00:12"))

      # Its first cycle opens on its Feb 15 start, then follows the contract's monthly anchor.
      expect(late_granted_cycles).to eq([Time.zone.parse("2027-02-15"), Time.zone.parse("2027-03-01")])
    end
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

  # The cycles keep the timezone the rate card was created in. May starts at 2027-05-01 00:00 UTC, while in the
  # customer's new timezone it would start on 30 April, at 23:00 UTC for Lisbon or 15:00 UTC for Tokyo.
  {
    "Europe/Lisbon" => "2027-04-30 23:00",
    "Asia/Tokyo" => "2027-04-30 15:00"
  }.each do |new_timezone, new_local_midnight|
    context "when the customer moves to #{new_timezone} after the April grant", :premium do
      before do
        tick(Time.zone.parse("2027-04-01 00:12"))
        travel_to(Time.zone.parse("2027-04-20 12:00")) do
          create_or_update_customer({external_id: "grants-customer", timezone: new_timezone})
        end
      end

      it "grants May once, when it starts in the card's timezone" do
        expect(customer.applicable_timezone).to eq(new_timezone)

        tick(Time.zone.parse(new_local_midnight) + 12.minutes)

        expect(granted_cycles).to eq(month_starts(1..4))

        tick(Time.zone.parse("2027-05-01 00:12"))
        tick(Time.zone.parse("2027-05-01 01:12"))

        expect(granted_cycles).to eq(month_starts(1..5))
        expect(wallet_json[:balance_cents]).to eq(5 * 10_000)
        expect(CatalogWalletCreditAllocation.where(organization:).sole.next_grant_at).to eq(Time.zone.parse("2027-06-01"))
      end
    end
  end

  context "with the billing run on the first of February" do
    it "settles the February grant before the arrears invoice" do
      travel_to(Time.zone.parse("2027-01-15 12:00")) do
        create_event({
          code: "grants-usage", transaction_id: SecureRandom.uuid, external_contract_id: "grants-contract",
          properties: {quantity: 150}
        })
      end

      travel_to(Time.zone.parse("2027-02-01 00:05")) do
        perform_enqueued_jobs { Clock::ScheduleBillingOperationsJob.perform_now }
      end

      expect(granted_cycles).to eq([january, Time.zone.parse("2027-02-01")])
      expect(Invoice.where(customer:).sole).to have_attributes(
        invoice_type: "contract",
        issuing_date: Date.new(2027, 2, 1),
        fees_amount_cents: 150 * 100,
        prepaid_credit_after_tax_amount_cents: 150 * 100,
        total_amount_cents: 0
      )
      expect(wallet_json[:balance_cents]).to eq(2 * 10_000 - 150 * 100) # both grants less the invoice
    end
  end

  context "with an instant contract invoice on the first of March" do
    let(:instant_rate_card) { true }

    it "settles the March grant before the instant invoice" do
      travel_to(Time.zone.parse("2027-03-01 00:05")) do
        create_event({
          code: "grants-instant-usage", transaction_id: SecureRandom.uuid, external_contract_id: "grants-contract",
          properties: {quantity: 250}
        })
      end

      invoice = Invoice.where(customer:).sole
      expect(invoice).to have_attributes(
        invoice_type: "contract",
        issuing_date: Date.new(2027, 3, 1),
        prepaid_credit_after_tax_amount_cents: 250 * 100,
        total_amount_cents: 0
      )
      expect(invoice.fees.sole).to have_attributes(
        pay_in_advance: true,
        units: 250,
        amount_cents: 250 * 100
      )
      expect(transactions_json.map { it.slice(*grant_entry.keys) }).to match_array(
        [grant_entry] * 3 + [
          {
            direction: "outbound", status: "settled", reason: "invoice_application", allocation_type: nil,
            credit_allocation_code: nil, invoice_requires_successful_payment: nil, credit_amount_cents: 250 * 100
          }
        ]
      )
      expect(granted_cycles).to eq([january, Time.zone.parse("2027-02-01"), Time.zone.parse("2027-03-01")])
      expect(wallet_json[:balance_cents]).to eq(3 * 10_000 - 250 * 100) # three grants less an invoice above the first two
    end
  end
end
