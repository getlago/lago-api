# frozen_string_literal: true

require "rails_helper"

# Amounts in cents, no tax on the organization or the customer.
#
# | Step                          | balance_cents | usage or draft     | ongoing_balance_cents   |
# |-------------------------------|---------------|--------------------|-------------------------|
# | Wallet created                | 0             | 0                  | 0 (shows the balance)   |
# | 300 of credit settled         | 30_000        | 0                  | 30_000                  |
# | 80 units at $1 (open window)  | 30_000        | 80 * 100 = 8_000   | 30_000 - 8_000 = 22_000 |
# | Billing run, 80 on a draft    | 30_000        | 8_000 (draft)      | 30_000 - 8_000 = 22_000 |
describe "Contract wallet ongoing balance" do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "cw-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "cw-contract") }
  let(:wallet) { contract.wallets.sole }
  let(:customer_params) { {external_id: "cw-customer", email: "cw@example.com", timezone: "UTC", currency: "USD"} }
  let(:january) { Time.zone.parse("2027-01-01") }
  let(:february) { Time.zone.parse("2027-02-01") }

  around do |example|
    travel_to(Time.zone.parse("2026-12-31 12:00:00"))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer(customer_params)
    create_metric({name: "CW usage", code: "cw-usage", aggregation_type: "sum_agg", field_name: "quantity"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "CW usage", code: "cw-product", product_type: "metered", billable_metric_code: "cw-usage"
      }})
    end

    create_rate_card("cw-card")
    create_plan_with_card("cw-plan", "cw-card")
    create_contract("cw-contract", "cw-plan")
    create_contract_wallet("cw-contract")
  end

  def create_rate_card(code)
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: code, code:, product_code: "cw-product", currency: "USD", proration: false,
        billing_timing: "arrears", display_on_invoice: true,
        rates: [{code: "r1", effective_from: january.iso8601, rate_model: "standard",
                 billing_interval_unit: "month", rate_properties: {amount: "1"}}]
      }})
    end
  end

  def create_plan_with_card(plan_code, rate_card_code)
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: plan_code, code: plan_code, currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/#{plan_code}/applied_rate_cards", {applied_rate_card: {rate_card_code:}})
    end
  end

  def create_contract(external_id, plan_code)
    travel_to(january + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id:, code: "default", external_customer_id: "cw-customer", plan_code:, started_at: january.iso8601
        }})
      end
    end
  end

  def create_contract_wallet(external_contract_id)
    travel_to(january + 10.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts/#{external_contract_id}/wallets", {contract_wallet: {
          code: "cw-credits", name: "CW credits", currency: "USD", priority: 10
        }})
      end
    end
  end

  # No endpoint funds a contract wallet yet, so the credit is settled through the ledger.
  def fund_wallet(at, credit_amount_cents)
    travel_to(at) do
      wallet_transaction = create(:catalog_wallet_transaction, :pending, catalog_wallet: wallet, credit_amount_cents:, organization:)

      expect { CatalogWallets::Ledger::SettleService.call!(wallet_transaction:) }
        .to have_enqueued_job(CatalogWallets::RefreshJob).with(contract)

      perform_all_enqueued_jobs
    end
  end

  def create_usage(external_contract_id, at, quantity)
    travel_to(at) do
      create_event({external_contract_id:, code: "cw-usage", timestamp: at.to_i, properties: {"quantity" => quantity}})
    end
  end

  def tick(at)
    travel_to(at) do
      Clock::ScheduleBillingOperationsJob.perform_now
      perform_all_enqueued_jobs
    end
  end

  def run_wallet_refresh_clock(at)
    travel_to(at) do
      Clock::RefreshContractWalletsOngoingBalanceJob.perform_now
      perform_all_enqueued_jobs
    end
  end

  def fetch_contract_wallet
    api_call { get_with_token(organization, "/api/v2/contracts/cw-contract/wallets/cw-credits") }[:contract_wallet]
  end

  it "refreshes the ongoing balance after a ledger settle, and on the clock after a usage event", :premium do
    expect(fetch_contract_wallet).to include(balance_cents: 0, ongoing_balance_cents: 0, last_ongoing_balance_sync_at: nil)

    fund_wallet(january + 1.hour, 30_000)

    expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000) # credit settled, no usage yet
    expect(Time.zone.parse(fetch_contract_wallet[:last_ongoing_balance_sync_at])).to eq(january + 1.hour)

    create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)

    expect(fetch_contract_wallet).to include(ongoing_balance_cents: 30_000) # the event only flags the contract
    expect(contract.reload.awaiting_wallet_refresh).to be(true)

    run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))

    expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000 - 8_000) # credit - 80 units at $1
    expect(Time.zone.parse(fetch_contract_wallet[:last_ongoing_balance_sync_at])).to eq(Time.zone.parse("2027-01-10 12:05:00"))
    expect(contract.reload.awaiting_wallet_refresh).to be(false)
  end

  context "with a 3-day grace period", :premium do
    let(:customer_params) { super().merge(billing_configuration: {invoice_grace_period: 3}) }
    let(:invoice) { customer.invoices.sole }

    before do
      fund_wallet(january + 1.hour, 30_000)
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))
    end

    it "keeps the draft in the ongoing balance after the billing run" do
      tick(february + 12.minutes)

      expect(invoice).to be_draft
      api_call { get_with_token(organization, "/api/v2/invoices/#{invoice.id}", {expands: %w[fees]}) }
      expect(json[:invoice]).to include(lago_id: invoice.id, status: "draft", fees_amount_cents: 8_000)
      expect(json[:invoice][:fees].sole).to include(external_contract_id: "cw-contract", units: "80.0", amount_cents: 8_000)
      expect(contract.reload.awaiting_wallet_refresh).to be(true) # flagged by the draft

      run_wallet_refresh_clock(february + 15.minutes)

      expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000 - 8_000) # credit - draft fee
      expect(Time.zone.parse(fetch_contract_wallet[:last_ongoing_balance_sync_at])).to eq(february + 15.minutes)
      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end
end
