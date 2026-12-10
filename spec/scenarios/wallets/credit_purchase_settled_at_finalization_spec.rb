# frozen_string_literal: true

require "rails_helper"

# No API route builds a purchase yet: the builder stands in for its top-up caller.
describe "Credit purchase settled at finalization", :premium do
  let(:organization) { create(:organization, :with_static_values, webhook_url: nil, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { organization.customers.find_by!(external_id: "acme") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:wallet) { contract.wallets.find_by!(code: "credits") }
  let(:tax_application) { "tax_on_purchase" }
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction,
      :pending,
      organization:,
      catalog_wallet: wallet,
      invoice_requires_successful_payment: false,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end
  let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }
  let(:charged_amount_cents) { 9_600 }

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
    invoice = Invoices::CreateCreditPurchaseService.call!(wallet_transaction:).invoice
    perform_all_enqueued_jobs
    invoice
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

  it "finalizes the taxed invoice, settles the credits, then charges the total" do
    invoice = purchase

    expect(fetch_invoice(invoice)).to include(
      invoice_type: "credit_purchase",
      status: "finalized",
      number: "ACM-8924-001-001", # the first number of the customer, never ACM-8924-DRAFT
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

    it "finalizes the invoice once the provider taxes land, settles the credits, then charges the total" do
      invoice = purchase

      expect(fetch_invoice(invoice)).to include(
        invoice_type: "credit_purchase",
        status: "finalized",
        number: "ACM-8924-001-001", # the first number of the customer, never ACM-8924-DRAFT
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
    end
  end

  context "when the wallet is taxed on consumption" do
    let(:tax_application) { "tax_on_consumption" }
    let(:charged_amount_cents) { 8_000 }

    before do
      create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:)
    end

    it "finalizes the untaxed invoice without the provider, settles the credits, then charges the price" do
      invoice = purchase

      expect(fetch_invoice(invoice)).to include(
        invoice_type: "credit_purchase",
        status: "finalized",
        number: "ACM-8924-001-001", # the first number of the customer, never ACM-8924-DRAFT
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
    end
  end
end
