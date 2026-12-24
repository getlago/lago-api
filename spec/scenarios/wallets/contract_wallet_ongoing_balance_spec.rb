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
# | Draft deleted                 | 30_000        | 0                  | 30_000                  |
#
# Paid credit allocation: threshold 25_000, credit 7_000, purchase 5_500,
# with an event between the refresh that queues the top-up and the top-up
# | Step                      | balance_cents | usage         | ongoing_balance_cents   | <= 25_000?           |
# |---------------------------|---------------|---------------|-------------------------|----------------------|
# | 80 units, clock refresh   | 30_000        | 8_000         | 30_000 - 8_000 = 22_000 | yes: top-up queued   |
# | -80 units, top-up runs    | 30_000        | 8_000 - 8_000 | 30_000                  | no: nothing bought   |
# | or 8 units, top-up runs   | 30_000        | 8_000 + 800   | 30_000 - 8_800 = 21_200 | yes: 7_000 for 5_500 |
# | purchase invoice paid     | 37_000        | 8_800         | 37_000 - 8_800 = 28_200 | no                   |
#
# Free credit allocation: threshold 5_000, credit 3_000, purchase 0
# | Step                      | balance_cents | usage | ongoing_balance_cents | <= 5_000?         |
# |---------------------------|---------------|-------|-----------------------|-------------------|
# | 100 of credit settled     | 10_000        | 0     | 10_000                | no                |
# | 80 units, clock refresh   | 10_000        | 8_000 | 2_000                 | yes: settle 3_000 |
# | refresh after the settle  | 13_000        | 8_000 | 5_000                 | yes: settle 3_000 |
# | refresh after the settle  | 16_000        | 8_000 | 8_000                 | no                |
#
# Paid credit allocation: threshold 5_000, credit 6_000, purchase 4_500, its invoice finalized
# before or after the payment, Stripe customer with a default card, the charge is processing at first
# | Step                      | balance_cents | usage  | ongoing_balance_cents          | <= 5_000?                                        |
# |---------------------------|---------------|--------|--------------------------------|--------------------------------------------------|
# | 100 of credit settled     | 10_000        | 0      | 10_000                         | no                                               |
# | 80 units, clock refresh   | 10_000        | 8_000  | 2_000 + 0 pending              | yes: pending 6_000, invoice 4_500 charged        |
# | 50 more units, clock      | 10_000        | 13_000 | -3_000 + 6_000 pending = 3_000 | yes, but an automatic top-up is pending: nothing |
# | or the charge succeeds    | 16_000        | 8_000  | 8_000                          | no                                               |
# | 10 more units, clock      | 16_000        | 9_000  | 7_000                          | no                                               |
describe "Contract wallet ongoing balance" do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "cw-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "cw-contract") }
  let(:wallet) { contract.wallets.sole }
  let(:wallet_attributes) { {} }
  let(:customer_params) { {external_id: "cw-customer", email: "cw@example.com", timezone: "UTC", currency: "USD"} }
  let(:january) { Time.zone.parse("2027-01-01") }
  let(:february) { Time.zone.parse("2027-02-01") }
  let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }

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
    create_contract_wallet("cw-contract", **wallet_attributes)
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

  def create_contract_wallet(external_contract_id, code: "cw-credits", **attributes)
    travel_to(january + 10.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts/#{external_contract_id}/wallets", {contract_wallet: {
          code:, name: "CW credits", currency: "USD", priority: 10, **attributes
        }})
      end
    end
  end

  def fund_wallet(at, credit_amount, wallet_code: "cw-credits")
    funded_wallet = contract.wallets.find_by!(code: wallet_code)

    travel_to(at) do
      expect do
        api_call(perform_jobs: false) do
          post_with_token(organization, "/api/v2/contracts/cw-contract/wallets/#{wallet_code}/transactions",
            {wallet_transaction: {credit_amount:, external_id: "#{wallet_code}-funding-0123456789"}})
        end
      end.to have_enqueued_job(CatalogWallets::RefreshJob).with(contract, wallet_ids: [funded_wallet.id])

      perform_all_enqueued_jobs
    end
  end

  def buy_credits(at, credit_amount, purchase_amount_cents)
    travel_to(at) do
      api_call do
        post_with_token(organization, "/api/v2/contracts/cw-contract/wallets/cw-credits/transactions",
          {wallet_transaction: {
            credit_amount:, purchase_amount_cents:, invoice_requires_successful_payment: true, external_id: "cw-purchase-0123456789"
          }})
      end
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

  def fetch_contract_wallet(code = "cw-credits")
    api_call { get_with_token(organization, "/api/v2/contracts/cw-contract/wallets/#{code}") }[:contract_wallet]
  end

  def fetch_contract_wallet_transactions
    api_call { get_with_token(organization, "/api/v2/contracts/cw-contract/wallets/cw-credits/transactions") }[:wallet_transactions]
  end

  def stub_stripe_charges
    setup_stripe_for(customer:)
    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/customers/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("customer_retrieve_response.json"))
    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/(customers/[^/]+/)?payment_methods/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("retrieve_payment_method_response.json"))
    stub_request(:post, payment_intents_url).and_return do
      {
        status: 200,
        body: {id: "pi_#{SecureRandom.hex(8)}", object: "payment_intent", status: "processing", amount: 4_500, currency: "usd"}.to_json
      }
    end
  end

  def fail_purchase_charge(invoice, at)
    receive_purchase_event(invoice, at, "payment_intent.payment_failed", "requires_payment_method")
  end

  def succeed_purchase_charge(invoice, at)
    receive_purchase_event(invoice, at, "payment_intent.succeeded", "succeeded")
  end

  def receive_purchase_event(invoice, at, type, status)
    travel_to(at) do
      PaymentProviders::Stripe::HandleEventService.call!(
        organization:,
        event_json: {
          id: "evt_purchase", object: "event", type:,
          data: {object: {
            id: invoice.payments.sole.provider_payment_id, object: "payment_intent", status:, payment_method: "pm_acme",
            metadata: {lago_invoice_id: invoice.id, lago_customer_id: customer.id}
          }}
        }.to_json
      )
      perform_all_enqueued_jobs(except: [CatalogWallets::ThresholdTopUp::CreateJob])
    end
  end

  def automatic_top_ups
    api_call(perform_jobs: false) do
      get_with_token(organization, "/api/v2/contracts/cw-contract/wallets/cw-credits/transactions")
    end[:wallet_transactions].select { it[:allocation_type] == "ongoing_balance" }
  end

  def create_paid_credit_allocation(invoice_requires_successful_payment: true)
    create(
      :catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet, code: "cw-purchase",
      threshold_amount_cents: 5_000, credit_amount_cents: 6_000, purchase_amount_cents: 4_500,
      invoice_requires_successful_payment:, priority: 20
    )
  end

  it "refreshes the ongoing balance after a ledger settle, and on the clock after a usage event", :premium do
    expect(fetch_contract_wallet).to include(balance_cents: 0, ongoing_balance_cents: 0, last_ongoing_balance_sync_at: nil)

    fund_wallet(january + 1.hour, "300")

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
      fund_wallet(january + 1.hour, "300")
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

    it "gives the draft back to the ongoing balance once it is deleted" do
      tick(february + 12.minutes)
      run_wallet_refresh_clock(february + 15.minutes)

      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 30_000 - 8_000) # credit - draft fee

      travel_to(february + 20.minutes) do
        api_call { delete_with_token(organization, "/api/v2/invoices/#{invoice.id}") }
      end

      expect(contract.reload.awaiting_wallet_refresh).to be(true) # flagged by the delete

      run_wallet_refresh_clock(february + 25.minutes)

      expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000) # no draft left, no usage since
      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end

    context "with a threshold top-up waiting in the queue when the draft is deleted" do
      before do
        create_usage("cw-contract", february - 1.minute, 20)
        create(
          :catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet,
          threshold_amount_cents: 20_000, credit_amount_cents: 3_000, purchase_amount_cents: 0,
          invoice_requires_successful_payment: false
        )
        tick(february + 12.minutes)
        travel_to(february + 15.minutes) do
          Clock::RefreshContractWalletsOngoingBalanceJob.perform_now
          perform_enqueued_jobs(only: CatalogWallets::RefreshJob)
        end
        travel_to(february + 16.minutes) do
          api_call(perform_jobs: false) { delete_with_token(organization, "/api/v2/invoices/#{invoice.id}") }
        end
      end

      it "gives the draft back before the check, then tops nothing up" do
        # Read without the API helper, which runs the queued jobs: credit - draft of 100 units, at the threshold
        expect(wallet.reload.ongoing_balance_cents).to eq(30_000 - 10_000)

        travel_to(february + 17.minutes) { perform_enqueued_jobs(only: CatalogWallets::ThresholdTopUp::CreateJob) }

        expect(CatalogWallets::ThresholdTopUp::CreateJob).not_to have_been_enqueued
        expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000) # above the threshold again
        expect(wallet.transactions.allocation_type_ongoing_balance).to be_empty
      end
    end

    it "moves the draft from the ongoing balance to the balance once it is finalized" do
      tick(february + 12.minutes)
      run_wallet_refresh_clock(february + 15.minutes)

      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 30_000 - 8_000) # credit - draft fee

      travel_to(february + 20.minutes) do
        api_call { put_with_token(organization, "/api/v2/invoices/#{invoice.id}/finalize", {}) }
      end

      expect(invoice.reload).to have_attributes(
        status: "finalized",
        fees_amount_cents: 8_000,
        prepaid_credit_after_tax_amount_cents: 8_000,
        total_amount_cents: 0 # 8_000 of fees - 8_000 of credit
      )
      # The payment's own refresh runs at once: credit - 80 units at $1, with no draft left and no usage since
      expect(fetch_contract_wallet).to include(balance_cents: 30_000 - 8_000, ongoing_balance_cents: 30_000 - 8_000)
      expect(Time.zone.parse(fetch_contract_wallet[:last_ongoing_balance_sync_at])).to eq(february + 20.minutes)
      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "with a threshold top-up waiting in the queue when a usage event arrives", :premium do
    let(:automatic_entries) { wallet.transactions.allocation_type_ongoing_balance }
    let(:purchase_invoices) { customer.invoices.where(invoice_type: :credit_purchase) }

    before do
      fund_wallet(january + 1.hour, "300")
      create(
        :catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet,
        threshold_amount_cents: 25_000, credit_amount_cents: 7_000, purchase_amount_cents: 5_500,
        invoice_requires_successful_payment: false
      )
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      travel_to(Time.zone.parse("2027-01-10 12:05:00")) do
        Clock::RefreshContractWalletsOngoingBalanceJob.perform_now
        perform_enqueued_jobs(only: CatalogWallets::RefreshJob)
      end
      travel_to(Time.zone.parse("2027-01-10 12:06:00")) do
        create_event(
          {external_contract_id: "cw-contract", code: "cw-usage", timestamp: Time.current.to_i, properties: {"quantity" => late_quantity}},
          perform_jobs: false
        )
        perform_enqueued_jobs(only: Events::PostProcessJob)
      end
    end

    def run_threshold_top_up
      travel_to(Time.zone.parse("2027-01-10 12:07:00")) do
        perform_enqueued_jobs(only: CatalogWallets::ThresholdTopUp::CreateJob)
        perform_enqueued_jobs(only: Invoices::FinalizeCreditPurchaseJob)
      end
    end

    context "with a correction of the usage" do
      let(:late_quantity) { -80 }

      it "buys nothing" do
        # Read without the API helper, which runs the queued jobs: credit - 80 units at $1, below the threshold
        expect(wallet.reload.ongoing_balance_cents).to eq(30_000 - 8_000)
        expect(CatalogWallets::ThresholdTopUp::CreateJob).to have_been_enqueued.with(wallet.id)

        run_threshold_top_up

        expect(automatic_entries).to be_empty
        expect(purchase_invoices).to be_empty
        expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000) # 80 - 80 units
      end
    end

    context "with more usage" do
      let(:late_quantity) { 8 }

      it "buys the credit once, without waiting for the next clock run, then adds it at the payment" do
        run_threshold_top_up

        expect(automatic_entries.sole).to have_attributes(status: "pending", credit_amount_cents: 7_000)
        expect(purchase_invoices.sole).to have_attributes(status: "finalized", fees_amount_cents: 5_500)
        expect(wallet.reload.balance_cents).to eq(30_000) # no credit until the payment

        run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:10:00"))

        # credit - 88 units at $1, at or below the threshold
        expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000 - 8_800)
        expect(automatic_entries.reload.count).to eq(1)

        travel_to(Time.zone.parse("2027-01-10 13:00:00")) { create_payment(customer, purchase_invoices.sole, 5_500) }

        # credit + purchase - 88 units at $1
        expect(fetch_contract_wallet).to include(balance_cents: 30_000 + 7_000, ongoing_balance_cents: 37_000 - 8_800)
        expect(automatic_entries.reload.sole).to be_settled
      end
    end
  end

  context "with a tax_on_purchase wallet on a customer taxed at 20%", :premium do
    before do
      create_tax({name: "VAT", code: "vat_20", rate: 20})
      create_or_update_customer(customer_params.merge(tax_codes: ["vat_20"]))
      create_contract_wallet("cw-contract", code: "cw-purchase", tax_application: "tax_on_purchase")
      fund_wallet(january + 1.hour, "40", wallet_code: "cw-purchase")
      fund_wallet(january + 1.hour, "300")
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
    end

    it "takes the usage before tax from the tax_on_purchase wallet, then taxes what it leaves" do
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))

      expect(fetch_contract_wallet("cw-purchase")).to include(
        balance_cents: 4_000,
        ongoing_balance_cents: 0 # pays 4_000 of the 80 units at $1 (8_000), before tax
      )
      expect(fetch_contract_wallet).to include(
        balance_cents: 30_000,
        ongoing_balance_cents: 30_000 - (4_000 + 800) # credit - (8_000 - 4_000 left + 20% VAT on it)
      )
    end
  end

  context "when the customer is taxed by a provider", :premium do
    let(:usage_at) { Time.zone.parse("2027-01-10 12:00:00") }

    before do
      tax_integration = create(:anrok_integration, organization:)
      create(:anrok_customer, integration: tax_integration, customer:)
      create(:netsuite_collection_mapping, integration: tax_integration, mapping_type: :fallback_item,
        settings: {external_id: "1", external_account_code: "11", external_name: ""})
      stub_nango_action(anrok_draft_taxes_answer(rate: 0.1))
      fund_wallet(january + 1.hour, "300")
      create_usage("cw-contract", usage_at, 80)
    end

    it "keeps the contract flagged through a provider outage and refreshes the wallet on the next clock run" do
      stub_nango_action(status: 503, body: "")

      expect { run_wallet_refresh_clock(usage_at + 5.minutes) }.to raise_error(Integrations::Aggregator::ServerError)

      expect(a_request(:post, nango_action_endpoint)).to have_been_made.times(6)
      expect(contract.reload.awaiting_wallet_refresh).to be(true)
      expect(customer.error_details.tax_error).to be_empty
      expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000)
      expect(Time.zone.parse(fetch_contract_wallet[:last_ongoing_balance_sync_at])).to eq(january + 1.hour)

      stub_nango_action(anrok_draft_taxes_answer(rate: 0.1))
      run_wallet_refresh_clock(usage_at + 10.minutes)

      expect(fetch_contract_wallet).to include(
        balance_cents: 30_000,
        ongoing_balance_cents: 30_000 - (8_000 + 800) # credit - (80 units at $1 + 10% provider tax)
      )
      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end

    context "when the provider calls are throttled for a few minutes" do
      let(:throttle) { instance_double(Throttling::Base) }

      before do
        allow(Throttling).to receive(:for).with(:anrok).and_return(throttle)
        allow(throttle).to receive(:check) { Time.current >= usage_at + 8.minutes }
      end

      it "gives up without a dead job and refreshes the wallet on a later clock run" do
        expect { run_wallet_refresh_clock(usage_at + 5.minutes) }.not_to raise_error

        expect(throttle).to have_received(:check).exactly(10).times
        expect(a_request(:post, nango_action_endpoint)).not_to have_been_made
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
        expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000)

        run_wallet_refresh_clock(usage_at + 10.minutes)

        expect(fetch_contract_wallet).to include(balance_cents: 30_000, ongoing_balance_cents: 30_000 - (8_000 + 800))
        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end
  end

  context "with a free ongoing-balance credit allocation", :premium do
    let(:transaction_keys) do
      %i[
        reason allocation_type status credit_amount_cents purchase_amount_cents invoice_requires_successful_payment
        credit_allocation_code lago_invoice_id
      ]
    end

    before do
      create(
        :catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet, code: "cw-refill",
        threshold_amount_cents: 5_000, credit_amount_cents: 3_000, purchase_amount_cents: 0,
        invoice_requires_successful_payment: false, priority: 20
      )
    end

    it "settles the credit allocation in successive rounds until the ongoing balance is above the threshold" do
      fund_wallet(january + 1.hour, "100")
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))

      expect(fetch_contract_wallet).to include(
        balance_cents: 16_000, # 10_000 + 3_000 + 3_000
        ongoing_balance_cents: 8_000 # 16_000 - 8_000
      )
      expect(fetch_contract_wallet_transactions.map { it.slice(*transaction_keys) }).to match_array([
        {reason: "credit_allocation", allocation_type: "ongoing_balance", status: "settled", credit_amount_cents: 3_000,
         purchase_amount_cents: 0, invoice_requires_successful_payment: nil, credit_allocation_code: "cw-refill",
         lago_invoice_id: nil},
        {reason: "credit_allocation", allocation_type: "ongoing_balance", status: "settled", credit_amount_cents: 3_000,
         purchase_amount_cents: 0, invoice_requires_successful_payment: nil, credit_allocation_code: "cw-refill",
         lago_invoice_id: nil},
        {reason: "top_up", allocation_type: nil, status: "settled", credit_amount_cents: 10_000,
         purchase_amount_cents: 0, invoice_requires_successful_payment: nil, credit_allocation_code: nil, lago_invoice_id: nil}
      ])
    end
  end

  context "with a paid ongoing-balance credit allocation", :premium do
    before do
      stub_stripe_charges
      create_paid_credit_allocation
      fund_wallet(january + 1.hour, "100")
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))
    end

    it "creates one pending entry with its purchase invoice, and no second one at a later refresh" do
      ongoing_balance_entry = fetch_contract_wallet_transactions.select { it[:allocation_type] == "ongoing_balance" }.sole
      expect(ongoing_balance_entry).to include(
        reason: "credit_allocation", status: "pending", credit_amount_cents: 6_000, purchase_amount_cents: 4_500,
        invoice_requires_successful_payment: true, credit_allocation_code: "cw-purchase", lago_invoice_id: nil
      )
      expect(customer.invoices.credit_purchase.sole).to have_attributes(
        id: CatalogWalletTransaction.find(ongoing_balance_entry[:lago_id]).invoice_id, total_amount_cents: 4_500, currency: "USD", status: "open"
      )
      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: 2_000) # 10_000 - 8_000

      create_usage("cw-contract", Time.zone.parse("2027-01-12 12:00:00"), 50)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-12 12:05:00"))

      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: -3_000) # 10_000 - 13_000
      expect(fetch_contract_wallet_transactions.count { it[:allocation_type] == "ongoing_balance" }).to eq(1)
      expect(customer.invoices.credit_purchase.count).to eq(1)
      expect(a_request(:post, payment_intents_url).with(body: hash_including("amount" => "4500", "currency" => "usd")))
        .to have_been_made.once
    end

    it "waits for the next balance change after its charge fails, and tops up once the pause is over" do
      failed_at = Time.zone.parse("2027-01-10 13:00:00")
      fail_purchase_charge(customer.invoices.credit_purchase.sole, failed_at)

      expect(automatic_top_ups.pluck(:status)).to eq(%w[failed])
      expect(customer.invoices.credit_purchase.sole).to have_attributes(status: "closed")
      expect(CatalogWallets::ThresholdTopUp::CreateJob).not_to have_been_enqueued

      create_usage("cw-contract", failed_at + 30.minutes, 10)
      run_wallet_refresh_clock(failed_at + 35.minutes)

      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 1_000) # 10_000 - 9_000
      expect(automatic_top_ups.pluck(:status)).to eq(%w[failed])

      run_wallet_refresh_clock(failed_at + 61.minutes)

      expect(automatic_top_ups.pluck(:status)).to eq(%w[failed])

      create_usage("cw-contract", failed_at + 90.minutes, 10)
      run_wallet_refresh_clock(failed_at + 95.minutes)

      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 0) # 10_000 - 10_000
      expect(automatic_top_ups.pluck(:status)).to match_array(%w[failed pending])
      expect(customer.invoices.credit_purchase.order(:created_at).pluck(:status, :total_amount_cents))
        .to eq([["closed", 4_500], ["open", 4_500]])
      expect(a_request(:post, payment_intents_url)).to have_been_made.twice
    end
  end

  context "with a paid ongoing-balance credit allocation whose invoice is finalized before its payment", :premium do
    let(:purchase_invoices) { customer.invoices.credit_purchase.order(:created_at) }

    before do
      stub_stripe_charges
      create_paid_credit_allocation(invoice_requires_successful_payment: false)
      fund_wallet(january + 1.hour, "100")
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))
    end

    it "creates one pending entry with its finalized invoice, and no second one at a later refresh" do
      expect(automatic_top_ups.sole).to include(
        status: "pending", credit_amount_cents: 6_000, purchase_amount_cents: 4_500,
        invoice_requires_successful_payment: false, lago_invoice_id: purchase_invoices.sole.id
      )
      expect(purchase_invoices.sole).to have_attributes(status: "finalized", payment_status: "pending", total_amount_cents: 4_500)
      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: 2_000) # 10_000 - 8_000

      create_usage("cw-contract", Time.zone.parse("2027-01-12 12:00:00"), 50)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-12 12:05:00"))

      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: -3_000) # 10_000 - 13_000
      expect(automatic_top_ups.pluck(:status)).to eq(%w[pending])
      expect(a_request(:post, payment_intents_url).with(body: hash_including("amount" => "4500", "currency" => "usd")))
        .to have_been_made.once
    end

    it "adds the credits once when the charge succeeds" do
      succeed_purchase_charge(purchase_invoices.sole, Time.zone.parse("2027-01-10 13:00:00"))

      expect(fetch_contract_wallet).to include(
        balance_cents: 16_000, # 10_000 + 6_000
        ongoing_balance_cents: 8_000 # 16_000 - 8_000
      )

      create_usage("cw-contract", Time.zone.parse("2027-01-12 12:00:00"), 10)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-12 12:05:00"))

      expect(fetch_contract_wallet).to include(balance_cents: 16_000, ongoing_balance_cents: 7_000) # 16_000 - 9_000
      expect(automatic_top_ups.pluck(:status)).to eq(%w[settled])
    end

    it "waits for the next balance change after its charge fails, and tops up once the pause is over" do
      failed_at = Time.zone.parse("2027-01-10 13:00:00")
      fail_purchase_charge(purchase_invoices.sole, failed_at)

      expect(automatic_top_ups.pluck(:status)).to eq(%w[failed])
      expect(wallet.reload.balance_cents).to eq(10_000)
      expect(purchase_invoices.sole).to have_attributes(status: "finalized", payment_status: "failed")
      expect(CatalogWallets::ThresholdTopUp::CreateJob).not_to have_been_enqueued

      create_usage("cw-contract", failed_at + 30.minutes, 10)
      run_wallet_refresh_clock(failed_at + 35.minutes)

      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 1_000) # 10_000 - 9_000
      expect(automatic_top_ups.pluck(:status)).to eq(%w[failed])

      run_wallet_refresh_clock(failed_at + 61.minutes)

      expect(automatic_top_ups.pluck(:status)).to eq(%w[failed])

      create_usage("cw-contract", failed_at + 90.minutes, 10)
      run_wallet_refresh_clock(failed_at + 95.minutes)

      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 0) # 10_000 - 10_000
      expect(automatic_top_ups.pluck(:status)).to match_array(%w[failed pending])
      expect(purchase_invoices.pluck(:status, :total_amount_cents)).to eq([["finalized", 4_500], ["finalized", 4_500]])
      expect(a_request(:post, payment_intents_url)).to have_been_made.twice
    end
  end

  context "with a paid automatic top-up and no payment provider", :premium do
    let(:invoice_requires_successful_payment) { true }

    before do
      create_paid_credit_allocation(invoice_requires_successful_payment:)
      fund_wallet(january + 1.hour, "100")
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))
    end

    it "keeps one pending allocation with a hidden invoice and no spendable purchased credits" do
      invoice = customer.invoices.credit_purchase.sole
      expect(invoice).to have_attributes(status: "open", payment_status: "pending", total_amount_cents: 4_500)
      expect(invoice.payments).to be_empty
      get_with_token(organization, "/api/v2/invoices/#{invoice.id}")
      expect(response).to have_http_status(:not_found)
      expect(automatic_top_ups.sole).to include(
        status: "pending", invoice_requires_successful_payment: true, remaining_credit_amount_cents: 0, lago_invoice_id: nil
      )
      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: 2_000) # 10_000 - 8_000

      create_usage("cw-contract", Time.zone.parse("2027-01-12 12:00:00"), 50)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-12 12:05:00"))

      # Still below the 5_000 threshold even after counting the 6_000 pending credits.
      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: -3_000) # 10_000 - 13_000
      expect(automatic_top_ups.pluck(:status)).to eq(%w[pending])
      expect(customer.invoices.credit_purchase.sole).to eq(invoice)
    end

    context "when the invoice can finalize before payment" do
      let(:invoice_requires_successful_payment) { false }

      it "keeps the invoice visible and the purchased credits unspendable" do
        invoice = customer.invoices.credit_purchase.sole
        invoice_json = api_call { get_with_token(organization, "/api/v2/invoices/#{invoice.id}") }[:invoice]

        expect(invoice_json).to include(status: "finalized", payment_status: "pending")
        expect(automatic_top_ups.sole).to include(status: "pending", remaining_credit_amount_cents: 0, lago_invoice_id: invoice.id)
        expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: 2_000) # 10_000 - 8_000
      end
    end
  end

  context "with a tax-on-purchase automatic top-up, Anrok, and no payment provider", :premium do
    let(:wallet_attributes) { {tax_application: "tax_on_purchase"} }
    let(:tax_integration) { create(:anrok_integration, organization:) }

    before do
      create(:anrok_customer, integration: tax_integration, customer:)
      create(
        :anrok_collection_mapping,
        integration: tax_integration,
        organization:,
        mapping_type: :prepaid_credit,
        settings: {external_id: "prepaid-credit"}
      )
      stub_nango_action(anrok_draft_taxes_answer(rate: 0.1))
      create_paid_credit_allocation
      fund_wallet(january + 1.hour, "100")
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))
    end

    it "applies Anrok taxes without exposing the invoice or releasing the purchased credits" do
      invoice = customer.invoices.credit_purchase.sole
      expect(invoice).to have_attributes(
        status: "open", payment_status: "pending", tax_status: "succeeded",
        taxes_amount_cents: 450, total_amount_cents: 4_950 # 4_500 + 10% Anrok tax
      )
      expect(invoice.payments).to be_empty

      get_with_token(organization, "/api/v2/invoices/#{invoice.id}")
      expect(response).to have_http_status(:not_found)
      expect(automatic_top_ups.sole).to include(
        status: "pending", invoice_requires_successful_payment: true, remaining_credit_amount_cents: 0, lago_invoice_id: nil
      )
      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: 2_000) # 10_000 - 8_000
    end
  end

  context "with a paid top-up that lifts the wallet above a paid credit allocation's threshold", :premium do
    let(:top_up_invoice) { customer.invoices.credit_purchase.sole }

    before do
      stub_stripe_charges
      create_paid_credit_allocation
      fund_wallet(january + 1.hour, "100")
      buy_credits(january + 2.hours, "50", 4_500)
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))
    end

    it "waits for the next balance change after the charge of the paid top-up fails" do
      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 2_000) # 10_000 - 8_000
      expect(automatic_top_ups).to be_empty # 2_000 + 5_000 pending = 7_000, above 5_000

      failed_at = Time.zone.parse("2027-01-10 13:00:00")
      fail_purchase_charge(top_up_invoice, failed_at)

      expect(CatalogWallets::ThresholdTopUp::CreateJob).not_to have_been_enqueued

      travel_to(failed_at) { perform_all_enqueued_jobs }

      expect(fetch_contract_wallet_transactions.find { it[:reason] == "top_up" && it[:purchase_amount_cents] == 4_500 })
        .to include(status: "failed")
      expect(automatic_top_ups).to be_empty # 2_000 + 0 pending is at or below 5_000, but nothing rechecked it

      create_usage("cw-contract", failed_at + 10.minutes, 10)
      run_wallet_refresh_clock(failed_at + 15.minutes)

      expect(fetch_contract_wallet).to include(ongoing_balance_cents: 1_000) # 10_000 - 9_000
      expect(automatic_top_ups.pluck(:status)).to eq(%w[pending])
      expect(customer.invoices.credit_purchase.order(:created_at).pluck(:status)).to eq(%w[closed open])
    end
  end

  context "with a paid ongoing-balance credit allocation for a customer without a payment method", :premium do
    let(:stripe_provider) { create(:stripe_provider, organization:) }

    before do
      customer.update!(payment_provider: :stripe, payment_provider_code: stripe_provider.code)
      create(:stripe_customer, customer:, payment_provider: stripe_provider, provider_customer_id: "cus_123456789")

      create_paid_credit_allocation
      fund_wallet(january + 1.hour, "100")
      create_usage("cw-contract", Time.zone.parse("2027-01-10 12:00:00"), 80)
      run_wallet_refresh_clock(Time.zone.parse("2027-01-10 12:05:00"))
    end

    it "creates no entry and no purchase invoice" do
      expect(fetch_contract_wallet_transactions.pluck(:allocation_type)).not_to include("ongoing_balance")
      expect(customer.invoices.credit_purchase).to be_empty
      expect(fetch_contract_wallet).to include(balance_cents: 10_000, ongoing_balance_cents: 2_000) # 10_000 - 8_000
    end
  end
end
