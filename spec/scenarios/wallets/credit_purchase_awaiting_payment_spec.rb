# frozen_string_literal: true

require "rails_helper"

# No API route builds a purchase yet: the builder stands in for its top-up caller.
describe "Credit purchase waiting for its payment", :premium do
  include_context "with webhook tracking"

  let(:premium_integrations) { [] }
  let(:organization) do
    create(:organization, :with_static_values, feature_flags: %w[product_catalog catalog_wallets], premium_integrations:)
  end
  let(:customer) { organization.customers.find_by!(external_id: "acme") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:wallet) { contract.wallets.find_by!(code: "credits") }
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction,
      :pending,
      organization:,
      catalog_wallet: wallet,
      invoice_requires_successful_payment: true,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end
  let(:payment_intents_url) { "https://api.stripe.com/v1/payment_intents" }

  before do
    create_or_update_customer({external_id: "acme", currency: "EUR"})
    create_tax({name: "VAT", code: "vat_20", rate: 20})

    api_call do
      post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/wallets", {contract_wallet: {
        code: "credits", name: "Credits", currency: "EUR", tax_application: "tax_on_purchase", tax_codes: ["vat_20"]
      }})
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

  def webhook_types
    webhooks_sent.pluck(:webhook_type)
  end

  shared_examples "a purchase finalized once paid" do
    it "finalizes the invoice, settles the credits and tells the merchant" do
      invoice = customer.invoices.sole

      expect(request_invoice(invoice)[:invoice]).to include(
        invoice_type: "credit_purchase",
        status: "finalized",
        number: "ACM-8924-001-001", # the first number of the customer, never ACM-8924-DRAFT
        total_amount_cents: 9_600, # 8_000 + 20% of the wallet tax
        payment_status: "succeeded"
      )
      expect(fetch_wallet).to include(balance_cents: 10_000) # the 10_000 credits
      expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "settled")
      expect(webhook_types.count("invoice.paid_credit_added")).to eq(1)
    end
  end

  context "when Stripe charges the purchase" do
    include_context "with Stripe configured for customer"

    before do
      stub_request(:get, "https://api.stripe.com/v1/payment_methods/#{stripe_pm_id}")
        .and_return(status: 200, body: {id: stripe_pm_id, object: "payment_method", type: "card"}.to_json)
    end

    context "when the charge succeeds" do
      before do
        stub_request(:post, payment_intents_url).and_return(
          status: 200,
          body: {id: "pi_purchase", object: "payment_intent", status: "succeeded", amount: 9_600, currency: "eur"}.to_json
        )
        stub_request(:post, "#{payment_intents_url}/pi_purchase")
          .and_return(status: 200, body: {id: "pi_purchase", object: "payment_intent"}.to_json)

        build_purchase
        perform_all_enqueued_jobs
      end

      it_behaves_like "a purchase finalized once paid"

      it "charges the taxed total once" do
        expect(
          a_request(:post, payment_intents_url).with(body: hash_including("amount" => "9600", "currency" => "eur"))
        ).to have_been_made.once
      end

      it "gives Stripe the final number once the invoice is finalized" do
        expect(
          a_request(:post, "#{payment_intents_url}/pi_purchase")
            .with(body: hash_including("description" => "ACM-8924-001-001"))
        ).to have_been_made.once
      end

      context "when the organization issues receipts" do
        let(:premium_integrations) { %w[issue_receipts] }

        it "issues one receipt for the payment of the finalized invoice" do
          invoice = customer.invoices.sole

          expect(invoice).to have_attributes(status: "finalized", number: "ACM-8924-001-001")
          expect(PaymentReceipt.where(payment: invoice.payments.sole).count).to eq(1)
          expect(webhook_types.count("payment_receipt.created")).to eq(1)
        end
      end
    end

    context "when the charge is declined" do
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

      it "closes the purchase and fails its credits" do
        invoice = build_purchase
        perform_all_enqueued_jobs

        expect(invoice.reload).to have_attributes(status: "closed", payment_status: "failed")
        expect(request_invoice(invoice)).to include(code: "invoice_not_found") # a closed invoice is never served
        expect(response).to have_http_status(:not_found)
        expect(fetch_wallet).to include(balance_cents: 0)
        expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "failed")
        expect(webhook_types).not_to include("invoice.paid_credit_added")
      end
    end
  end

  context "when nothing can charge the purchase" do
    it "keeps the purchase open until a payment is recorded" do
      invoice = build_purchase
      perform_all_enqueued_jobs

      expect(invoice.reload).to have_attributes(status: "open", payment_status: "pending", total_amount_cents: 9_600)
      request_invoice(invoice)
      expect(response).to have_http_status(:not_found) # an open invoice is not served until it is paid
      expect(fetch_wallet).to include(balance_cents: 0)
      expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "pending")
    end

    context "when the whole total is paid by hand" do
      before do
        invoice = build_purchase
        perform_all_enqueued_jobs
        create_payment(customer, invoice, 9_600)
      end

      it_behaves_like "a purchase finalized once paid"
    end

    it "refuses a payment for part of the total" do
      invoice = build_purchase
      perform_all_enqueued_jobs

      expect(create_payment(customer, invoice, 5_000, raise_on_error: false)).to include(
        error_details: {amount_cents: ["invalid_amount"]}
      )
      expect(response).to have_http_status(:unprocessable_content)
      expect(invoice.reload).to have_attributes(status: "open", payment_status: "pending")
      expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "pending")
    end

    context "when the purchase waits for its provider taxes" do
      before do
        create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:)
      end

      it "refuses a payment recorded by hand" do
        invoice = build_purchase
        perform_all_enqueued_jobs(except: [Invoices::ProviderTaxes::PullTaxesAndApplyJob])

        expect(create_payment(customer, invoice, 8_000, perform_jobs: false, raise_on_error: false))
          .to include(code: "invoice_taxes_pending")
        expect(response).to have_http_status(:forbidden)
        expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending", payment_status: "pending")
        expect(invoice.payments).to be_empty
      end
    end
  end
end
