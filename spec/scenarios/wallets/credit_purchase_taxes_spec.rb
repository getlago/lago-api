# frozen_string_literal: true

require "rails_helper"

# No API route builds a purchase yet: the builder stands in for its top-up caller.
describe "Credit purchase waiting for its taxes", :premium do
  include_context "with webhook tracking"

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { organization.customers.find_by!(external_id: "acme") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:wallet) { contract.wallets.find_by!(code: "credits") }
  let(:tax_application) { "tax_on_purchase" }
  let(:wallet_tax_codes) { ["vat_20"] }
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
  let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }

  before do
    create_or_update_customer({external_id: "acme", currency: "EUR"})
    setup_stripe_for(customer:)
    create_tax({name: "VAT", code: "vat_20", rate: 20})

    api_call do
      post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/wallets", {contract_wallet: {
        code: "credits", name: "Credits", currency: "EUR", tax_application:, tax_codes: wallet_tax_codes
      }})
    end

    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/customers/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("customer_retrieve_response.json"))
    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/customers/[^/]+/payment_methods/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("retrieve_payment_method_response.json"))
    # The charge stays processing: what follows a payment outcome is out of this flow.
    stub_request(:post, payment_intents_url).and_return do |request|
      amount = Rack::Utils.parse_nested_query(request.body)["amount"].to_i
      {status: 200, body: {id: "pi_purchase", object: "payment_intent", status: "processing", amount:, currency: "eur"}.to_json}
    end
  end

  def build_purchase
    Invoices::CreateCreditPurchaseService.call!(wallet_transaction:).invoice
  end

  def request_invoice(invoice)
    api_call(perform_jobs: false, raise_on_error: false) { get_with_token(organization, "/api/v1/invoices/#{invoice.id}") }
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
      expect(invoice.payments.sole).to have_attributes(amount_cents: total_amount_cents, payable_payment_status: "processing")

      request_invoice(invoice)
      expect(response).to have_http_status(:not_found) # an open invoice is not served until it is paid

      expect(fetch_wallet).to include(balance_cents: 0) # no credit until the payment succeeds
      expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "pending")
      expect(webhook_types).not_to include("invoice.created", "customer.tax_provider_error")
    end
  end

  context "when Lago computes the taxes" do
    it "requests the payment of the taxed total at build" do
      # Stage 1: the top-up builds its purchase, taxed with the wallet's tax
      invoice = build_purchase

      expect(invoice).to have_attributes(
        status: "open",
        fees_amount_cents: 8_000,
        taxes_amount_cents: 1_600, # 8_000 * 20% of the wallet tax
        total_amount_cents: 9_600 # 8_000 + 1_600
      )
      expect(enqueued_jobs(only: [Invoices::ProviderTaxes::PullTaxesAndApplyJob])).to be_empty

      # Stage 2: the payment requested at build charges the total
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
      # Stage 1: the top-up builds its purchase, untaxed until the provider answers
      invoice = build_purchase

      expect(invoice).to have_attributes(
        status: "open",
        tax_status: "pending",
        fees_amount_cents: 8_000,
        taxes_amount_cents: 0,
        total_amount_cents: 0 # unknown until the provider answers
      )
      expect(enqueued_jobs(only: [Invoices::Payments::CreateJob])).to be_empty

      # Stage 2: the tax job pulls the provider's taxes, then requests the payment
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

        expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed", total_amount_cents: 0)
        expect(invoice.error_details.tax_error.sole.details).to eq("tax_error" => error_code, "tax_error_message" => error_message)

        request_invoice(invoice)
        expect(response).to have_http_status(:not_found) # a closed invoice is never served

        expect(fetch_wallet).to include(balance_cents: 0)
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

      # The last attempt closes the purchase, then raises for the dead jobs; the close's webhook is sent after.
      def perform_until_closed
        perform_all_enqueued_jobs
      rescue Integrations::Aggregator::TimeoutError
        perform_all_enqueued_jobs
      end

      it "tries the provider 6 times, then sends the job to the dead jobs" do
        build_purchase

        expect { perform_all_enqueued_jobs }.to raise_error(Integrations::Aggregator::TimeoutError)
        expect(anrok_client).to have_received(:post_with_response).exactly(6).times
      end

      it_behaves_like "a purchase closed on a tax failure",
        "tax_provider_unavailable",
        "Taxes could not be computed for this credit purchase."
    end
  end

  context "when the customer's VIES check is pending" do
    let(:organization) do
      create(:organization, country: "FR", feature_flags: %w[product_catalog catalog_wallets], billing_entities: [create(:billing_entity, country: "FR")])
    end
    let(:vat_number) { "IT12345678901" }
    # The customer's taxes apply when the wallet has none.
    let(:wallet_tax_codes) { [] }

    before do
      # The customer's address and tax id are synced to its Stripe customer.
      stub_request(:post, %r{\Ahttps://api\.stripe\.com/v1/customers/[^/]+\z})
        .and_return(status: 200, body: get_stripe_fixtures("customer_retrieve_response.json"))

      update_billing_entity(customer.billing_entity, {eu_tax_management: true})
      create_or_update_customer({
        external_id: "acme", country: "IT", address_line1: "123 Via Marconi", city: "Roma", zipcode: "00146"
      })

      # The VIES check fails without draining the delayed retry it schedules, which would fail again forever.
      mock_vies_check_unavailable(vat_number, fault: "GLOBAL_MAX_CONCURRENT_REQ")
      create_or_update_customer({external_id: "acme", tax_identification_number: vat_number}, perform_jobs: false)
      perform_enqueued_jobs(only: Customers::ViesCheckJob)
      perform_all_enqueued_jobs(except: [Customers::ViesCheckJob])
      queue_adapter.enqueued_jobs.reject! { |job| job[:job] == Customers::ViesCheckJob }
    end

    it "requests the payment once the check sets the customer's taxes" do
      expect(customer.taxes.sole.code).to eq("lago_eu_it_standard")

      # Stage 1: the top-up builds its purchase, untaxed while the check is pending
      invoice = build_purchase
      perform_all_enqueued_jobs

      expect(invoice.reload).to have_attributes(
        status: "open",
        tax_status: "pending",
        fees_amount_cents: 8_000,
        taxes_amount_cents: 0, # not the Italian VAT
        total_amount_cents: 0 # unknown until the check ends
      )
      expect(a_request(:post, payment_intents_url)).not_to have_been_made

      # Stage 2: VIES answers, the customer's taxes change, then the purchase is taxed and its payment requested
      mock_vies_check(vat_number)
      Customers::ViesCheckJob.perform_now(customer.reload)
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
