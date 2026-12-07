# frozen_string_literal: true

require "rails_helper"

# No API route builds a purchase yet: the builder stands in for its top-up caller.
describe "Credit purchase waiting for its taxes", :premium do
  include_context "with webhook tracking"

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:billing_entity) { organization.default_billing_entity }
  let(:customer) do
    create(:customer, organization:, billing_entity:, external_id: "acme", currency: "EUR", payment_provider: :stripe, payment_provider_code: stripe_provider.code)
  end
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:tax_application) { "tax_on_purchase" }
  let(:wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, code: "credits", currency: "EUR", tax_application:, balance_cents: 5_000)
  end
  let(:wallet_tax) { create(:tax, organization:, rate: 20) }
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction,
      :pending,
      organization:,
      catalog_wallet: wallet,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end

  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:stripe_customer_id) { "cus_123456789" }
  let(:stripe_payment_method_id) { "pm_123456" }
  let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }

  before do
    create(:catalog_wallet_applied_tax, catalog_wallet: wallet, tax: wallet_tax, organization:) if wallet_tax

    stripe_customer = create(:stripe_customer, customer:, payment_provider: stripe_provider, provider_customer_id: stripe_customer_id)
    create(:payment_method, payment_provider_customer: stripe_customer, provider_method_id: stripe_payment_method_id, is_default: true)

    stub_request(:get, "https://api.stripe.com/v1/customers/#{stripe_customer_id}").and_return(
      status: 200,
      body: get_stripe_fixtures("customer_retrieve_response.json") { it["invoice_settings"]["default_payment_method"] = stripe_payment_method_id }
    )
    stub_request(:get, "https://api.stripe.com/v1/customers/#{stripe_customer_id}/payment_methods/#{stripe_payment_method_id}").and_return(
      status: 200,
      body: get_stripe_fixtures("retrieve_payment_method_response.json") do |method|
        method["id"] = stripe_payment_method_id
        method["customer"] = stripe_customer_id
      end
    )
    # The charge stays processing: what follows a payment outcome is out of this flow.
    stub_request(:post, payment_intents_url).and_return do |request|
      amount = Rack::Utils.parse_nested_query(request.body)["amount"].to_i
      {status: 200, body: {id: "pi_purchase", object: "payment_intent", status: "processing", amount:, currency: "eur"}.to_json}
    end
  end

  def build_purchase
    Invoices::CreateCreditPurchaseService.call!(wallet_transaction:).invoice
  end

  def invoice_api_status(invoice)
    get_with_token(organization, "/api/v1/invoices/#{invoice.id}")
    response.status
  end

  def fetch_wallet
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits") }[:contract_wallet]
  end

  def fetch_transaction
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions") }[:wallet_transactions].sole
  end

  def payment_intent_request(amount_cents)
    a_request(:post, payment_intents_url).with(body: hash_including("amount" => amount_cents.to_s, "currency" => "eur"))
  end

  def webhook_types
    webhooks_sent.pluck(:webhook_type)
  end

  shared_examples "a purchase waiting for its payment" do |total_amount_cents|
    it "keeps the purchase hidden and its credits pending" do
      invoice = customer.invoices.sole

      expect(invoice).to have_attributes(status: "open", payment_status: "pending", total_amount_cents:)
      expect(invoice_api_status(invoice)).to eq(404) # an open invoice is not served until it is paid
      expect(invoice.payments.sole).to have_attributes(amount_cents: total_amount_cents, payable_payment_status: "processing")
      expect(fetch_wallet).to include(balance_cents: 5_000) # no credit until the payment succeeds
      expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "pending")
      expect(webhook_types).not_to include("invoice.created", "customer.tax_provider_error")
    end
  end

  context "when Lago computes the taxes" do
    it "requests the payment of the taxed total at build" do
      invoice = build_purchase

      expect(invoice).to have_attributes(
        status: "open",
        fees_amount_cents: 8_000,
        taxes_amount_cents: 1_600, # 8_000 * 20% of the wallet tax
        total_amount_cents: 9_600 # 8_000 + 1_600
      )
      expect(enqueued_jobs(only: [Invoices::ProviderTaxes::PullTaxesAndApplyJob])).to be_empty

      perform_all_enqueued_jobs

      expect(payment_intent_request(9_600)).to have_been_made.once
    end

    context "when the payment is requested" do
      before do
        build_purchase
        perform_all_enqueued_jobs
      end

      it_behaves_like "a purchase waiting for its payment", 9_600
    end
  end

  context "when the customer is linked to a tax provider" do
    let(:tax_integration) { create(:anrok_integration, organization:) }
    let(:anrok_client) { instance_double(LagoHttpClient::Client) }
    let(:nango_action_endpoint) { "https://api.nango.dev/action/trigger" }
    # The provider's 10% on the 80.00 purchase: 8.00 of tax
    let(:provider_tax_amount_cents) { 800 }

    before do
      create(:anrok_customer, integration: tax_integration, customer:)
      create(
        :anrok_collection_mapping,
        integration: tax_integration,
        organization:,
        mapping_type: :prepaid_credit,
        settings: {external_id: "prepaid-credit"}
      )

      allow(LagoHttpClient::Client).to receive(:new).and_call_original
      allow(LagoHttpClient::Client).to receive(:new).with(nango_action_endpoint, anything).and_return(anrok_client)
      allow(anrok_client).to receive(:post_with_response) do
        response = instance_double(Net::HTTPOK)
        allow(response).to receive(:body).and_return(provider_answer)
        response
      end
    end

    # The provider answers for the fees it receives, so its fee entry carries the purchase fee id.
    def provider_answer
      invoice = customer.invoices.sole

      {
        succeededInvoices: [{
          id: invoice.id,
          issuing_date: Time.current.to_date.iso8601,
          sub_total_excluding_taxes: 8_000,
          taxes_amount_cents: provider_tax_amount_cents,
          currency: "EUR",
          fees: [{
            item_id: invoice.fees.sole.id,
            item_code: "prepaid-credit",
            amount_cents: 8_000,
            tax_amount_cents: provider_tax_amount_cents,
            tax_breakdown: [{name: "GST/HST", rate: "0.10", tax_amount: provider_tax_amount_cents, type: "tax"}]
          }]
        }],
        failedInvoices: []
      }.to_json
    end

    it "requests the payment only once the provider taxes land" do
      invoice = build_purchase

      expect(invoice).to have_attributes(
        status: "open",
        tax_status: "pending",
        taxes_amount_cents: 0,
        total_amount_cents: 8_000 # the price, until the provider answers
      )
      expect(enqueued_jobs(only: [Invoices::Payments::CreateJob])).to be_empty

      perform_all_enqueued_jobs

      expect(anrok_client).to have_received(:post_with_response).once do |payload, _headers|
        expect(payload[:action_name]).to eq("anrok-create-ephemeral-transaction") # the draft estimate: nothing is reported yet
        expect(payload[:input].sole["fees"].sole).to include("item_code" => "prepaid-credit")
      end
      expect(invoice.reload).to have_attributes(
        tax_status: "succeeded",
        taxes_amount_cents: 800, # the provider's tax, not the wallet's 20%
        total_amount_cents: 8_800 # 8_000 + 800
      )
      expect(payment_intent_request(8_800)).to have_been_made.once
    end

    context "when the payment is requested" do
      before do
        build_purchase
        perform_all_enqueued_jobs
      end

      it_behaves_like "a purchase waiting for its payment", 8_800
    end

    context "when the wallet is taxed on consumption" do
      let(:tax_application) { "tax_on_consumption" }

      it "requests the payment of the price at build without calling the provider" do
        invoice = build_purchase
        perform_all_enqueued_jobs

        expect(anrok_client).not_to have_received(:post_with_response)
        expect(invoice.reload).to have_attributes(status: "open", tax_status: nil, taxes_amount_cents: 0, total_amount_cents: 8_000)
        expect(payment_intent_request(8_000)).to have_been_made.once
      end
    end

    shared_examples "a purchase closed on a tax failure" do |error_code, error_message|
      it "closes the purchase, fails its credits and requests no payment" do
        invoice = build_purchase

        perform_until_closed

        expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed", total_amount_cents: 8_000)
        expect(invoice.error_details.tax_error.sole.details).to eq("tax_error" => error_code, "tax_error_message" => error_message)
        expect(invoice_api_status(invoice)).to eq(404) # a closed invoice is never served
        expect(fetch_wallet).to include(balance_cents: 5_000)
        expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "failed")
        expect(a_request(:post, payment_intents_url)).not_to have_been_made
        expect(webhooks_sent.select { it[:webhook_type] == "customer.tax_provider_error" }.sole).to include(
          "tax_provider_customer_error" => {
            "lago_customer_id" => customer.id,
            "external_customer_id" => "acme",
            "tax_provider" => "anrok",
            "tax_provider_code" => tax_integration.code,
            "provider_error" => {"message" => error_message, "error_code" => error_code}
          }
        )
      end
    end

    context "when the provider refuses the purchase" do
      def provider_answer
        File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json"))
      end

      def perform_until_closed
        perform_all_enqueued_jobs
      end

      it_behaves_like "a purchase closed on a tax failure", "taxDateTooFarInFuture", "Service failure"
    end

    context "when the provider times out on every attempt" do
      before do
        allow(anrok_client).to receive(:post_with_response).and_raise(Net::ReadTimeout)
      end

      # The last attempt closes the purchase, then re-raises for the dead jobs.
      def perform_until_closed
        expect { perform_all_enqueued_jobs }.to raise_error(Integrations::Aggregator::TimeoutError)
        expect(anrok_client).to have_received(:post_with_response).exactly(6).times

        perform_all_enqueued_jobs
      end

      it_behaves_like "a purchase closed on a tax failure",
        "tax_provider_unavailable",
        "Taxes could not be computed for this credit purchase."
    end
  end

  context "when the customer's VIES check is pending" do
    let(:billing_entity) { create(:billing_entity, organization:, country: "FR", eu_tax_management: true) }
    let(:vat_number) { "IT12345678901" }
    let(:customer) do
      create(
        :customer,
        organization:,
        billing_entity:,
        external_id: "acme",
        currency: "EUR",
        country: "IT",
        tax_identification_number: vat_number,
        payment_provider: :stripe,
        payment_provider_code: stripe_provider.code
      )
    end
    # The customer's taxes apply when the wallet has none.
    let(:wallet_tax) { nil }
    let(:italian_tax) { create(:tax, organization:, code: "lago_eu_it_standard", rate: 22) }

    before do
      create(:tax, organization:, code: "lago_eu_reverse_charge", rate: 0)
      create(:customer_applied_tax, customer:, tax: italian_tax, organization:)
      create(:pending_vies_check, customer:)
    end

    it "requests the payment once the check sets the customer's taxes" do
      invoice = build_purchase
      perform_all_enqueued_jobs

      expect(invoice.reload).to have_attributes(
        status: "open",
        tax_status: "pending",
        taxes_amount_cents: 0,
        total_amount_cents: 8_000 # the price, until the check ends: not the 22% Italian VAT
      )
      expect(a_request(:post, payment_intents_url)).not_to have_been_made

      mock_vies_check(vat_number)
      Customers::ViesCheckJob.perform_now(customer)
      perform_all_enqueued_jobs

      expect(invoice.reload).to have_attributes(
        status: "open",
        tax_status: "succeeded",
        taxes_amount_cents: 0, # a valid EU VAT number outside France: reverse charge
        total_amount_cents: 8_000
      )
      expect(invoice.applied_taxes.sole.tax_code).to eq("lago_eu_reverse_charge")
      expect(payment_intent_request(8_000)).to have_been_made.once
      expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "pending")
    end
  end
end
