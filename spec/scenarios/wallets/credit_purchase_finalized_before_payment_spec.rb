# frozen_string_literal: true

require "rails_helper"

describe "Credit purchase finalized before its payment", :premium do
  include_context "with webhook tracking"

  let(:organization) { create(:organization, :with_static_values, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { organization.customers.find_by!(external_id: "acme") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:wallet) { contract.wallets.find_by!(code: "credits") }
  let(:tax_application) { "tax_on_purchase" }
  let(:wallet_transaction) { wallet.transactions.sole }
  let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }
  let(:charged_amount_cents) { 9_600 }
  let(:purchased_at) { Time.zone.parse("2026-12-02 10:00:00") }
  let(:paid_at) { Time.zone.parse("2026-12-05 10:00:00") }

  around do |example|
    travel_to(purchased_at)
    example.run
  ensure
    travel_back
  end

  # Declared before the Stripe context, whose setup reads the customer.
  before do
    create_or_update_customer({external_id: "acme", currency: "EUR"})
    create_tax({name: "VAT", code: "vat_20", rate: 20})

    api_call do
      post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/wallets", {contract_wallet: {
        code: "credits", name: "Credits", currency: "EUR", tax_application:, tax_codes: ["vat_20"]
      }})
    end
    stub_request(:post, payment_intents_url).and_return(
      status: 200,
      body: {id: "pi_purchase", object: "payment_intent", status: "succeeded", amount: charged_amount_cents, currency: "eur"}.to_json
    )
    stub_request(:get, "https://api.stripe.com/v1/payment_methods/#{stripe_pm_id}")
      .and_return(status: 200, body: {id: stripe_pm_id, object: "payment_method", type: "card"}.to_json)
  end

  include_context "with Stripe configured for customer"

  def purchase
    entry = api_call(perform_jobs: false) do
      post_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions", {wallet_transaction: {
        credit_amount: "100.00", purchase_amount_cents: 8_000, invoice_requires_successful_payment: false, external_id: "top-up-1"
      }})
    end[:wallet_transaction]
    expect(entry).to include(status: "pending", invoice_requires_successful_payment: false)

    perform_all_enqueued_jobs(except: [Invoices::Payments::CreateJob])
    wallet_transaction.invoice
  end

  def charge_purchase
    travel_to(paid_at)
    perform_all_enqueued_jobs
  end

  def fetch_invoice(invoice)
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v1/invoices/#{invoice.id}") }[:invoice]
  end

  def fetch_wallet
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits") }[:contract_wallet]
  end

  def fetch_transactions
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions") }[:wallet_transactions]
  end

  def finalization_webhooks
    webhooks_sent.select { it[:webhook_type] == "invoice.paid_credit_added" }
  end

  shared_examples "a purchase finalized before its payment" do |total_amount_cents|
    it "finalizes the invoice and keeps the credits pending" do
      invoice = purchase

      expect(fetch_invoice(invoice)).to include(
        status: "finalized",
        number: "ACM-8924-001-001", # the first number of the customer, never ACM-8924-DRAFT
        issuing_date: "2026-12-02",
        total_amount_cents:,
        payment_status: "pending"
      )
      expect(fetch_wallet).to include(balance_cents: 0) # no credit until the payment succeeds
      expect(fetch_transactions.sole).to include(lago_id: wallet_transaction.id, status: "pending")
      expect(finalization_webhooks.count).to eq(1)
      expect(a_request(:post, payment_intents_url)).not_to have_been_made
    end
  end

  it_behaves_like "a purchase finalized before its payment", 9_600 # 8_000 + 20%

  it "charges the taxed total of the finalized invoice, then settles the credits" do
    invoice = purchase
    charge_purchase

    expect(fetch_invoice(invoice)).to include(
      invoice_type: "credit_purchase",
      status: "finalized",
      number: "ACM-8924-001-001", # the number given before the payment
      issuing_date: "2026-12-02", # the purchase date, three days before the payment
      fees_amount_cents: 8_000,
      taxes_amount_cents: 1_600, # 8_000 * 20%
      total_amount_cents: 9_600, # 8_000 + 1_600
      payment_status: "succeeded"
    )
    expect(fetch_wallet).to include(balance_cents: 10_000) # the 10_000 credits
    expect(fetch_transactions.sole).to include(lago_id: wallet_transaction.id, status: "settled")
    expect(
      a_request(:post, payment_intents_url).with(body: hash_including("amount" => "9600", "currency" => "eur", "description" => / - Invoice ACM-8924-001-001\z/))
    ).to have_been_made.once
    expect(invoice.payments.sole).to have_attributes(
      provider_payment_id: "pi_purchase",
      amount_cents: 9_600,
      payable_payment_status: "succeeded"
    )
    expect(finalization_webhooks.count).to eq(1)
  end

  context "when the charge is refused" do
    before do
      stub_request(:post, payment_intents_url).and_return(
        status: 402,
        body: {
          error: {
            type: "card_error",
            code: "card_declined",
            message: "Your card was declined.",
            payment_intent: {id: "pi_declined", object: "payment_intent", status: "requires_payment_method"}
          }
        }.to_json
      )
    end

    it "fails the credits, then settles them once the finalized invoice is paid" do
      invoice = purchase
      charge_purchase

      expect(fetch_invoice(invoice)).to include(status: "finalized", number: "ACM-8924-001-001", payment_status: "failed")
      expect(fetch_wallet).to include(balance_cents: 0)
      expect(fetch_transactions.sole).to include(lago_id: wallet_transaction.id, status: "failed")

      create_payment(customer, invoice, 9_600)

      expect(fetch_invoice(invoice)).to include(status: "finalized", number: "ACM-8924-001-001", payment_status: "succeeded")
      expect(fetch_wallet).to include(balance_cents: 10_000) # the 10_000 credits
      expect(fetch_transactions.sole).to include(lago_id: wallet_transaction.id, status: "settled")
      expect(finalization_webhooks.count).to eq(1)
    end
  end

  context "when the customer is linked to a tax provider" do
    let(:tax_integration) { create(:anrok_integration, organization:) }
    let(:charged_amount_cents) { 8_800 }

    before do
      create(:anrok_customer, integration: tax_integration, customer:)
      create(
        :anrok_collection_mapping,
        integration: tax_integration,
        organization:,
        mapping_type: :prepaid_credit,
        settings: {external_id: "prepaid-credit"}
      )

      # The provider taxes each fee it receives at 10%
      stub_nango_action(anrok_draft_taxes_answer(rate: 0.1))
    end

    it_behaves_like "a purchase finalized before its payment", 8_800 # 8_000 + the provider's 10%

    it "charges the total taxed by the provider, then settles the credits" do
      invoice = purchase
      charge_purchase

      expect(fetch_invoice(invoice)).to include(
        invoice_type: "credit_purchase",
        status: "finalized",
        number: "ACM-8924-001-001", # the number given before the payment
        issuing_date: "2026-12-02", # the purchase date, three days before the payment
        fees_amount_cents: 8_000,
        taxes_amount_cents: 800, # the provider's 10% of 8_000, not the wallet's 20%
        total_amount_cents: 8_800, # 8_000 + 800
        payment_status: "succeeded"
      )
      expect(fetch_wallet).to include(balance_cents: 10_000) # the 10_000 credits
      expect(fetch_transactions.sole).to include(lago_id: wallet_transaction.id, status: "settled")
      # The draft estimate, then the final report once the invoice has its number
      expect(nango_action_payloads.pluck("action_name"))
        .to eq(%w[anrok-create-ephemeral-transaction anrok-create-or-update-transaction])
      expect(
        a_request(:post, payment_intents_url).with(body: hash_including("amount" => "8800", "currency" => "eur", "description" => / - Invoice ACM-8924-001-001\z/))
      ).to have_been_made.once
      expect(invoice.payments.sole).to have_attributes(amount_cents: 8_800, payable_payment_status: "succeeded")
      expect(finalization_webhooks.count).to eq(1)
    end
  end

  context "when the wallet is taxed on consumption" do
    let(:tax_application) { "tax_on_consumption" }
    let(:charged_amount_cents) { 8_000 }

    before do
      create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:)
    end

    it_behaves_like "a purchase finalized before its payment", 8_000

    it "charges the price without the provider, then settles the credits" do
      invoice = purchase
      charge_purchase

      expect(fetch_invoice(invoice)).to include(
        invoice_type: "credit_purchase",
        status: "finalized",
        number: "ACM-8924-001-001", # the number given before the payment
        issuing_date: "2026-12-02", # the purchase date, three days before the payment
        fees_amount_cents: 8_000,
        taxes_amount_cents: 0,
        total_amount_cents: 8_000, # the price: a tax_on_consumption purchase is never taxed
        payment_status: "succeeded"
      )
      expect(fetch_wallet).to include(balance_cents: 10_000) # the 10_000 credits
      expect(fetch_transactions.sole).to include(lago_id: wallet_transaction.id, status: "settled")
      expect(a_request(:any, %r{api.nango.dev})).not_to have_been_made
      expect(
        a_request(:post, payment_intents_url).with(body: hash_including("amount" => "8000", "currency" => "eur", "description" => / - Invoice ACM-8924-001-001\z/))
      ).to have_been_made.once
      expect(invoice.payments.sole).to have_attributes(amount_cents: 8_000, payable_payment_status: "succeeded")
      expect(finalization_webhooks.count).to eq(1)
    end
  end
end
