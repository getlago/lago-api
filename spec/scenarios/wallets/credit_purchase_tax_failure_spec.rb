# frozen_string_literal: true

require "rails_helper"

# A purchase of 100.00 credits for 80.00, taxed by Anrok at 20% once its prepaid credit mapping exists:
# 8_000 + 1_600 = 9_600 to charge.
describe "Credit purchase failed on its taxes", :premium do
  include_context "with webhook tracking"

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { organization.customers.find_by!(external_id: "acme") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:wallet) { contract.wallets.find_by!(code: "credits") }
  let(:tax_integration) { create(:anrok_integration, organization:) }
  let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }
  let(:funded_cents) { 0 }

  around do |example|
    travel_to(Time.zone.parse("2026-12-02 10:00:00"))
    example.run
  ensure
    travel_back
  end

  # Declared before the Stripe context, whose setup reads the customer.
  before do
    create_or_update_customer({external_id: "acme", currency: "EUR"})
    create(:anrok_customer, integration: tax_integration, customer:)

    api_call do
      post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/wallets", {contract_wallet: {
        code: "credits", name: "Credits", currency: "EUR", tax_application: "tax_on_purchase"
      }})
    end

    stub_nango_action(->(request) { anrok_answer(request) })
    stub_charge(status: "succeeded")
    stub_request(:get, "https://api.stripe.com/v1/payment_methods/#{stripe_pm_id}")
      .and_return(status: 200, body: {id: stripe_pm_id, object: "payment_method", type: "card"}.to_json)
  end

  include_context "with Stripe configured for customer"

  # Anrok refuses a fee without a product (productExternalIdUnknown), and taxes the others at 20%.
  def anrok_answer(request)
    fees = JSON.parse(request.body).dig("input", 0, "fees")
    if fees.any? { it["item_code"].nil? }
      {status: 200, body: {succeededInvoices: [], failedInvoices: [{validation_errors: {type: "productExternalIdUnknown"}}]}.to_json}
    else
      anrok_draft_taxes_answer(rate: 0.2).call(request)
    end
  end

  def fix_mapping
    create(
      :anrok_collection_mapping,
      integration: tax_integration,
      organization:,
      mapping_type: :prepaid_credit,
      settings: {external_id: "prepaid-credit"}
    )
  end

  def stub_charge(status:)
    if status == "refused"
      stub_request(:post, payment_intents_url).and_return(
        status: 402,
        body: {error: {
          type: "card_error", code: "card_declined", message: "Your card was declined.",
          payment_intent: {id: "pi_declined", object: "payment_intent", status: "requires_payment_method"}
        }}.to_json
      )
    else
      payment_intents = 0
      stub_request(:post, payment_intents_url).and_return do
        payment_intents += 1
        {status: 200, body: {id: "pi_purchase_#{payment_intents}", object: "payment_intent", status:, amount: 9_600, currency: "eur"}.to_json}
      end
    end
  end

  def top_up(invoice_requires_successful_payment: false)
    api_call(perform_jobs: false) do
      post_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions", {wallet_transaction: {
        credit_amount: "100.00", purchase_amount_cents: 8_000, invoice_requires_successful_payment:, external_id: "top-up-1"
      }})
    end
    perform_all_enqueued_jobs
    wallet.transactions.paid.sole.invoice
  end

  def fund_wallet(external_id:, except: nil)
    api_call(perform_jobs: false) do
      post_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions", {wallet_transaction: {
        credit_amount: "10.00", external_id:
      }})
    end
    perform_all_enqueued_jobs(except:)
  end

  def create_credit_allocation(invoice_requires_successful_payment: false, threshold_amount_cents: 5_000)
    create(
      :catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet,
      threshold_amount_cents:, credit_amount_cents: 10_000, purchase_amount_cents: 8_000,
      invoice_requires_successful_payment:
    )
  end

  def retry_taxes(invoice, path: "/api/v2/invoices/%s/retry_taxes", **options)
    api_call(perform_jobs: false, **options) { post_with_token(organization, format(path, invoice.id), {}) }
  end

  def request_invoice(invoice, version: "v1")
    api_call(perform_jobs: false, raise_on_error: false) do
      get_with_token(organization, "/api/#{version}/invoices/#{invoice.id}", {expands: ["error_details"]})
    end
  end

  def fetch_invoice(invoice, version: "v1")
    request_invoice(invoice, version:).tap { expect(response).to have_http_status(:ok) }[:invoice]
  end

  def listed_invoice_ids
    [
      "/api/v1/invoices?external_customer_id=acme",
      "/api/v2/invoices",
      "/api/v2/customers/acme/invoices"
    ].map { |path| api_call(perform_jobs: false) { get_with_token(organization, path) }[:invoices].pluck(:lago_id) }
  end

  def purchase_entry
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions") }[:wallet_transactions]
      .find { it[:purchase_amount_cents] == 8_000 }
  end

  def balance_cents
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits") }[:contract_wallet][:balance_cents]
  end

  def tax_error_webhooks
    webhooks_sent.select { it[:webhook_type] == "customer.tax_provider_error" }
  end

  def finalization_webhooks
    webhooks_sent.select { it[:webhook_type] == "invoice.paid_credit_added" }
  end

  def payment_intent_request
    a_request(:post, payment_intents_url).with(body: hash_including("amount" => "9600", "currency" => "eur"))
  end

  def expect_failed(invoice, tax_error:)
    [fetch_invoice(invoice), fetch_invoice(invoice, version: "v2")].each do |payload|
      expect(payload).to include(lago_id: invoice.id, invoice_type: "credit_purchase", status: "failed", total_amount_cents: 0)
      expect(payload[:error_details].sole).to include(error_code: "tax_error", details: hash_including(tax_error:))
    end
    expect(purchase_entry).to include(status: "failed", lago_invoice_id: invoice.id)
    expect(balance_cents).to eq(funded_cents)
  end

  shared_examples "a failed purchase retried by hand" do
    it "keeps the invoice visible as failed with its tax error, and fails the credits" do
      invoice = buy_credits

      expect_failed(invoice, tax_error: "productExternalIdUnknown")
      expect(listed_invoice_ids).to eq([[invoice.id]] * 3)
      expect(tax_error_webhooks.sole.dig("tax_provider_customer_error", "provider_error"))
        .to eq("message" => "Service failure", "error_code" => "productExternalIdUnknown")
      expect(a_request(:post, payment_intents_url)).not_to have_been_made
    end

    {"v2 retry_taxes" => "/api/v2/invoices/%s/retry_taxes", "v1 retry" => "/api/v1/invoices/%s/retry"}.each do |name, path|
      it "taxes the invoice again on a #{name} once the mapping is fixed, then settles the credits once paid" do
        invoice = buy_credits
        fix_mapping
        retry_taxes(invoice, path:)

        expect(purchase_entry).to include(status: "pending", lago_invoice_id: nil) # the invoice is hidden again
        expect(wallet.transactions.paid.sole.invoice_id).to eq(invoice.id)
        request_invoice(invoice)
        expect(response).to have_http_status(:not_found) # hidden while its taxes are computed

        perform_all_enqueued_jobs(except: [Invoices::Payments::CreateJob])

        expect(fetch_invoice(invoice)).to include(
          status: "finalized",
          fees_amount_cents: 8_000,
          taxes_amount_cents: 1_600, # 8_000 * 20%
          total_amount_cents: 9_600, # 8_000 + 1_600
          payment_status: "pending",
          error_details: []
        )
        expect(Invoices::Payments::CreateJob).to have_been_enqueued
        expect(balance_cents).to eq(funded_cents) # no credit until the payment succeeds

        perform_all_enqueued_jobs

        expect(fetch_invoice(invoice)).to include(status: "finalized", payment_status: "succeeded")
        expect(purchase_entry).to include(status: "settled")
        expect(balance_cents).to eq(funded_cents + 10_000)
        expect(payment_intent_request).to have_been_made.once
        expect(finalization_webhooks.count).to eq(1)
      end
    end

    it "fails the invoice and its credits again when retried without a fix" do
      invoice = buy_credits
      retry_taxes(invoice)
      perform_all_enqueued_jobs

      expect_failed(invoice, tax_error: "productExternalIdUnknown")
      expect(tax_error_webhooks.count).to eq(2) # one per failure
      expect(a_request(:post, payment_intents_url)).not_to have_been_made
    end

    it "refuses a payment while the invoice is failed" do
      invoice = buy_credits

      %w[v1 v2].each do |version|
        api_call(perform_jobs: false, raise_on_error: false) do
          post_with_token(organization, "/api/#{version}/invoices/#{invoice.id}/retry_payment", {})
        end
        expect([response.status, json[:code]]).to eq([(version == "v1") ? 405 : 422, "invalid_status"])

        api_call(perform_jobs: false, raise_on_error: false) do
          put_with_token(organization, "/api/#{version}/invoices/#{invoice.id}", {invoice: {payment_status: "succeeded"}})
        end
        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("payment_status_update_on_failed_invoice")
      end
      perform_all_enqueued_jobs

      expect(fetch_invoice(invoice)).to include(status: "failed", payment_status: "pending")
      expect_failed(invoice, tax_error: "productExternalIdUnknown")
      expect(a_request(:post, payment_intents_url)).not_to have_been_made
    end

    it "retries a refused payment once the retried invoice is finalized" do
      stub_charge(status: "refused")
      invoice = buy_credits
      fix_mapping
      retry_taxes(invoice)
      perform_all_enqueued_jobs

      expect(fetch_invoice(invoice)).to include(status: "finalized", total_amount_cents: 9_600, payment_status: "failed")
      expect(purchase_entry).to include(status: "failed")

      stub_charge(status: "succeeded")
      api_call { post_with_token(organization, "/api/v2/invoices/#{invoice.id}/retry_payment", {}) }

      expect(fetch_invoice(invoice)).to include(status: "finalized", payment_status: "succeeded")
      expect(purchase_entry).to include(status: "settled")
      expect(balance_cents).to eq(funded_cents + 10_000)
    end
  end

  context "with a manual top-up" do
    def buy_credits
      top_up
    end

    it_behaves_like "a failed purchase retried by hand"

    it "dates the invoice on the retry day, for the provider and once finalized" do
      invoice = top_up
      travel_to(Time.zone.parse("2026-12-05 10:00:00"))
      fix_mapping
      retry_taxes(invoice)
      perform_all_enqueued_jobs(except: [Invoices::Payments::CreateJob])

      retry_requests = nango_action_payloads.drop(1) # the first one is the purchase's, refused on 2026-12-02
      expect(retry_requests.map { [it["action_name"], it.dig("input", 0, "issuing_date"), it.dig("input", 0, "tax_date")] }).to eq([
        ["anrok-create-ephemeral-transaction", "2026-12-05", "2026-12-05"],
        ["anrok-create-or-update-transaction", "2026-12-05", "2026-12-05"]
      ])
      expect(fetch_invoice(invoice)).to include(status: "finalized", issuing_date: "2026-12-05", total_amount_cents: 9_600)
    end

    it "refuses a manual payment on the failed invoice" do
      invoice = top_up
      create_payment(customer, invoice, 9_600, perform_jobs: false, raise_on_error: false)

      expect(response).to have_http_status(:forbidden)
      perform_all_enqueued_jobs
      expect(fetch_invoice(invoice)).to include(status: "failed", payment_status: "pending", total_paid_amount_cents: 0)
      expect(purchase_entry).to include(status: "failed")
      expect(balance_cents).to eq(0)
    end

    it "refuses a retry once the contract is terminated" do
      invoice = top_up
      api_call { delete_with_token(organization, "/api/v2/contracts/acme-pro") }
      fix_mapping
      retry_taxes(invoice, raise_on_error: false)

      expect(response).to have_http_status(:forbidden)
      expect(json[:code]).to eq("contract_not_active")
      perform_all_enqueued_jobs
      expect_failed(invoice, tax_error: "productExternalIdUnknown")
    end

    context "when the purchase waits for its payment" do
      it "closes and hides the invoice, fails the credits and notifies the customer" do
        invoice = top_up(invoice_requires_successful_payment: true)

        request_invoice(invoice)
        expect(response).to have_http_status(:not_found)
        request_invoice(invoice, version: "v2")
        expect(response).to have_http_status(:not_found)
        expect(listed_invoice_ids).to eq([[]] * 3)
        expect(purchase_entry).to include(status: "failed", lago_invoice_id: nil) # a hidden invoice is not named
        expect(balance_cents).to eq(0)
        expect(tax_error_webhooks.count).to eq(1)
      end
    end

    context "when the provider times out on every attempt" do
      before do
        fix_mapping
        stub_nango_action_failing_with(Integrations::Aggregator::TimeoutError)
      end

      # The last attempt fails the purchase, then raises for the dead jobs; the webhook is sent after.
      def top_up_through_outage(**)
        top_up(**)
      rescue Integrations::Aggregator::TimeoutError
        perform_all_enqueued_jobs
        wallet.transactions.paid.sole.invoice
      end

      it "keeps the invoice visible as failed, then taxes it on a retry once the provider answers" do
        invoice = top_up_through_outage

        expect_failed(invoice, tax_error: "tax_provider_unavailable")
        expect(tax_error_webhooks.count).to eq(1)

        stub_nango_action(->(request) { anrok_answer(request) })
        retry_taxes(invoice)
        perform_all_enqueued_jobs(except: [Invoices::Payments::CreateJob])

        expect(fetch_invoice(invoice)).to include(status: "finalized", total_amount_cents: 9_600, payment_status: "pending")
        expect(purchase_entry).to include(status: "pending")
      end

      it "closes and hides the invoice of a purchase that waits for its payment" do
        invoice = top_up_through_outage(invoice_requires_successful_payment: true)

        request_invoice(invoice, version: "v2")
        expect(response).to have_http_status(:not_found)
        expect(purchase_entry).to include(status: "failed")
        expect(tax_error_webhooks.count).to eq(1)
      end
    end

    context "when the provider cannot resolve the customer's address" do
      before do
        fix_mapping
        create_credit_allocation
        stub_nango_action(status: 200, body: {
          succeededInvoices: [], failedInvoices: [{validation_errors: {type: "customerAddressCouldNotResolve"}}]
        }.to_json)
        stub_request(:post, "https://api.stripe.com/v1/customers/#{stripe_cus_id}")
          .and_return(status: 200, body: stripe_customer_response)
      end

      it "fails the invoice, starts no automatic top-up, and taxes it on a retry once the address is fixed" do
        invoice = top_up

        expect_failed(invoice, tax_error: "customerAddressCouldNotResolve")
        expect(customer.error_details.tax_error).to exist

        fund_wallet(external_id: "funding-1")
        fund_wallet(external_id: "funding-2")

        expect(balance_cents).to eq(2_000)
        expect(wallet.transactions.allocation_type_ongoing_balance).to be_empty # below the 5_000 threshold, but the customer has a tax error

        stub_nango_action(->(request) { anrok_answer(request) })
        create_or_update_customer({external_id: "acme", address_line1: "1 Main St", city: "Paris", zipcode: "75001", country: "FR"})
        retry_taxes(invoice)
        perform_all_enqueued_jobs(except: [Invoices::Payments::CreateJob])

        expect(customer.error_details.tax_error).to be_empty
        expect(fetch_invoice(invoice)).to include(status: "finalized", total_amount_cents: 9_600, payment_status: "pending")
      end
    end
  end

  context "with an automatic top-up" do
    let(:funded_cents) { 2_000 }

    # The first free top-up syncs the ongoing balance, the second moves it to 2_000, below the 5_000 threshold:
    # the wallet buys the allocation's credits.
    def buy_credits
      create_credit_allocation
      fund_wallet(external_id: "funding-1")
      fund_wallet(external_id: "funding-2")

      wallet.transactions.paid.sole.tap { expect(it).to have_attributes(allocation_type: "ongoing_balance") }.invoice
    end

    it_behaves_like "a failed purchase retried by hand"

    context "when the wallet bought again before the retry" do
      # Past the pause after the failure, the next balance change buys again. With the mapping fixed, that purchase
      # is finalized and waits for its payment; then the failed one is retried and waits too.
      def retry_next_to_a_pending_purchase(threshold_amount_cents: 5_000)
        create_credit_allocation(threshold_amount_cents:)
        fund_wallet(external_id: "funding-1")
        fund_wallet(external_id: "funding-2")
        failed_invoice = wallet.transactions.automatic_paid.sole.invoice

        travel_to(Time.zone.parse("2026-12-02 11:30:00"))
        fix_mapping
        fund_wallet(external_id: "funding-3", except: [Invoices::Payments::CreateJob])
        pending_invoice = wallet.transactions.automatic_paid.pending.sole.invoice

        retry_taxes(failed_invoice)
        expect(response).to have_http_status(:ok)
        perform_all_enqueued_jobs(except: [Invoices::Payments::CreateJob])

        [failed_invoice, pending_invoice]
      end

      it "retries the failed purchase, then settles the credits of each purchase once paid" do
        invoices = retry_next_to_a_pending_purchase

        invoices.each do |invoice|
          expect(fetch_invoice(invoice)).to include(status: "finalized", total_amount_cents: 9_600, payment_status: "pending")
        end
        expect(wallet.transactions.automatic_paid.pending.map(&:invoice)).to match_array(invoices)
        expect(balance_cents).to eq(3_000)

        perform_all_enqueued_jobs

        invoices.each { expect(fetch_invoice(it)).to include(payment_status: "succeeded") }
        expect(wallet.transactions.automatic_paid.map(&:status)).to eq(%w[settled settled])
        expect(balance_cents).to eq(23_000) # 3_000 funded + 10_000 per purchase
        expect(payment_intent_request).to have_been_made.twice
        expect(finalization_webhooks.count).to eq(2)
      end

      it "starts no other purchase on a balance change while they are pending" do
        retry_next_to_a_pending_purchase(threshold_amount_cents: 30_000)
        fund_wallet(external_id: "funding-4", except: [Invoices::Payments::CreateJob])

        expect(balance_cents).to eq(4_000) # 4_000 + 20_000 pending, still below the 30_000 threshold
        expect(wallet.transactions.automatic_paid.map(&:status)).to eq(%w[pending pending])
      end
    end

    context "when the provider times out on every attempt" do
      before do
        fix_mapping
        stub_nango_action_failing_with(Integrations::Aggregator::TimeoutError)
      end

      it "keeps the invoice visible as failed" do
        create_credit_allocation
        fund_wallet(external_id: "funding-1")
        # The last attempt fails the purchase, then re-raises.
        expect { fund_wallet(external_id: "funding-2") }.to raise_error(Integrations::Aggregator::TimeoutError)
        perform_all_enqueued_jobs

        invoice = wallet.transactions.paid.sole.invoice
        expect_failed(invoice, tax_error: "tax_provider_unavailable")
        expect(tax_error_webhooks.count).to eq(1)
      end
    end

    context "when the allocation's purchases wait for their payment" do
      it "closes and hides the invoice, fails the credits and notifies the customer" do
        create_credit_allocation(invoice_requires_successful_payment: true)
        fund_wallet(external_id: "funding-1")
        fund_wallet(external_id: "funding-2")

        invoice = wallet.transactions.paid.sole.invoice
        request_invoice(invoice, version: "v2")
        expect(response).to have_http_status(:not_found)
        expect(purchase_entry).to include(status: "failed", allocation_type: "ongoing_balance")
        expect(balance_cents).to eq(funded_cents)
        expect(tax_error_webhooks.count).to eq(1)
      end
    end
  end
end
