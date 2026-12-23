# frozen_string_literal: true

require "rails_helper"

describe "Credit purchase paid after its invoice is finalized", :premium do
  include_context "with webhook tracking"

  let(:organization) { create(:organization, :with_static_values, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { organization.customers.find_by!(external_id: "acme") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:wallet) { contract.wallets.find_by!(code: "credits") }
  let(:purchased_at) { Time.zone.parse("2026-12-02 10:00:00") }
  let(:paid_at) { Time.zone.parse("2026-12-05 10:00:00") }

  let(:wallet_transaction) { wallet.transactions.sole }
  let(:invoice_requires_successful_payment) { false }
  let(:invoice) { wallet_transaction.invoice }

  around do |example|
    travel_to(purchased_at)
    example.run
  ensure
    travel_back
  end

  before do
    create_or_update_customer({external_id: "acme", currency: "EUR"})
    create_tax({name: "VAT", code: "vat_20", rate: 20})

    api_call do
      post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/wallets", {contract_wallet: {
        code: "credits", name: "Credits", currency: "EUR", tax_application: "tax_on_purchase", tax_codes: ["vat_20"]
      }})
    end
  end

  def purchase_credits
    api_call do
      post_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions", {wallet_transaction: {
        credit_amount: "100.00", purchase_amount_cents: 8_000, invoice_requires_successful_payment:, external_id: "top-up-1"
      }})
    end
  end

  def stub_stripe_payment_method
    setup_stripe_for(customer:)
    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/customers/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("customer_retrieve_response.json"))
    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/(customers/[^/]+/)?payment_methods/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("retrieve_payment_method_response.json"))
  end

  def stub_stripe_charge(status)
    stub_stripe_payment_method
    stub_request(:post, "https://api.stripe.com/v1/payment_intents")
      .and_return(status: 200, body: {id: "pi_charge", object: "payment_intent", status:, amount: 9_600, currency: "eur"}.to_json)
  end

  def receive_stripe_event(type, status, payment_intent_id: "pi_charge", metadata: {}, perform_jobs: true)
    PaymentProviders::Stripe::HandleEventService.call!(
      organization:,
      event_json: {
        id: "evt_#{payment_intent_id}", object: "event", type:,
        data: {object: {
          id: payment_intent_id, object: "payment_intent", status:, amount: 9_600, currency: "eur", payment_method: "pm_acme",
          metadata: {lago_invoice_id: invoice.id, lago_customer_id: customer.id, **metadata}
        }}
      }.to_json
    )
    perform_all_enqueued_jobs if perform_jobs
  end

  def set_payment_status(status)
    api_call(perform_jobs: false) do
      put_with_token(organization, "/api/v2/invoices/#{invoice.id}", {invoice: {payment_status: status}})
    end
  end

  def fetch_invoice
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v1/invoices/#{invoice.id}") }[:invoice]
  end

  def fetch_wallet
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits") }[:contract_wallet]
  end

  def fetch_transaction
    api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/credits/transactions") }[:wallet_transactions].sole
  end

  shared_examples "a purchase settled by its payment" do
    it "settles the credits on the invoice finalized before the payment" do
      expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "settled")
      expect(fetch_wallet).to include(balance_cents: 10_000) # the 10_000 credits
      expect(fetch_invoice).to include(
        status: "finalized",
        number: "ACM-8924-001-001", # the number given at finalization
        issuing_date: "2026-12-02", # the purchase date, three days before the payment
        total_amount_cents: 9_600, # 8_000 + 20% of the wallet tax
        payment_status: "succeeded"
      )
      expect(webhooks_sent.pluck(:webhook_type)).to include("invoice.payment_status_updated")
      expect(webhooks_sent.pluck(:webhook_type).count("invoice.paid_credit_added")).to eq(1) # at finalization only
    end
  end

  context "when Stripe charges the invoice" do
    before do
      stub_stripe_charge("processing")
      purchase_credits
      travel_to(paid_at)
    end

    context "when the charge succeeds" do
      before { receive_stripe_event("payment_intent.succeeded", "succeeded") }

      it_behaves_like "a purchase settled by its payment"

      context "when a refusal arrives after the success" do
        before { receive_stripe_event("payment_intent.payment_failed", "requires_payment_method") }

        it_behaves_like "a purchase settled by its payment"

        it "does not report a payment failure" do
          expect(webhooks_sent.pluck(:webhook_type)).not_to include("contract_wallet_transaction.payment_failure")
        end
      end
    end

    it "recovers a lost resolution job when Stripe repeats the refusal" do
      receive_stripe_event("payment_intent.payment_failed", "requires_payment_method", perform_jobs: false)
      expect(enqueued_jobs(only: [Invoices::ResolveCreditPurchasePaymentJob]).size).to eq(1)
      ActiveJob::Base.queue_adapter.enqueued_jobs.delete_if { |job| job[:job] == Invoices::ResolveCreditPurchasePaymentJob }

      receive_stripe_event("payment_intent.payment_failed", "requires_payment_method", perform_jobs: false)
      receive_stripe_event("payment_intent.payment_failed", "requires_payment_method")

      expect(fetch_transaction).to include(status: "failed")
      webhook_types = webhooks_sent.pluck(:webhook_type)
      expect(webhook_types.count("contract_wallet_transaction.payment_failure")).to eq(1)
      expect(webhook_types.count("contract_wallet_transaction.updated")).to eq(1)
    end

    context "when the payment status changes before the purchase job runs" do
      it "keeps the refusal when a manual update repeats the failed status" do
        receive_stripe_event("payment_intent.payment_failed", "requires_payment_method", perform_jobs: false)
        set_payment_status("failed")

        perform_all_enqueued_jobs
        expect(webhooks_sent.pluck(:webhook_type).count("contract_wallet_transaction.payment_failure")).to eq(1)
      end

      it "reports the current refusal even when a manual failure was queued first" do
        set_payment_status("failed")
        set_payment_status("pending")
        receive_stripe_event("payment_intent.payment_failed", "requires_payment_method", perform_jobs: false)
        perform_all_enqueued_jobs

        expect(fetch_transaction).to include(status: "failed")
        expect(webhooks_sent.pluck(:webhook_type).count("contract_wallet_transaction.payment_failure")).to eq(1)
      end

      it "ignores an earlier refusal when the current failure is manual" do
        receive_stripe_event("payment_intent.payment_failed", "requires_payment_method", perform_jobs: false)
        set_payment_status("pending")
        set_payment_status("failed")
        perform_all_enqueued_jobs

        expect(fetch_transaction).to include(status: "failed")
        expect(webhooks_sent.pluck(:webhook_type)).not_to include("contract_wallet_transaction.payment_failure")
      end
    end

    context "when the charge is refused" do
      before { receive_stripe_event("payment_intent.payment_failed", "requires_payment_method") }

      it "fails the credits and leaves the invoice finalized" do
        expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "failed")
        expect(fetch_wallet).to include(balance_cents: 0)
        expect(fetch_invoice).to include(status: "finalized", number: "ACM-8924-001-001", payment_status: "failed")
      end

      it "reports the failure with the visible invoice ID once across duplicate callbacks" do
        receive_stripe_event("payment_intent.payment_failed", "requires_payment_method")

        failure = webhooks_sent.select { it[:webhook_type] == "contract_wallet_transaction.payment_failure" }.sole
        expect(failure[:contract_wallet_transaction]).to include("lago_id" => wallet_transaction.id, "status" => "failed", "lago_invoice_id" => invoice.id)
      end

      context "when the purchase waits for payment before finalization" do
        let(:invoice_requires_successful_payment) { true }

        it "reports the failure without the hidden invoice ID" do
          failure = webhooks_sent.select { it[:webhook_type] == "contract_wallet_transaction.payment_failure" }.sole
          expect(failure[:contract_wallet_transaction]).to include("lago_id" => wallet_transaction.id, "status" => "failed", "lago_invoice_id" => nil)
        end
      end

      context "when the invoice is paid later" do
        before { create_payment(customer, invoice, 9_600) }

        it_behaves_like "a purchase settled by its payment"
      end
    end
  end

  %w[v1 v2].each do |version|
    context "when an API #{version} request marks the invoice as failed" do
      before { purchase_credits }

      it "reports the entry update without a provider refusal" do
        api_call { put_with_token(organization, "/api/#{version}/invoices/#{invoice.id}", {invoice: {payment_status: "failed"}}) }

        expect(fetch_transaction).to include(status: "failed")
        expect(webhooks_sent.pluck(:webhook_type)).to include("contract_wallet_transaction.updated")
        expect(webhooks_sent.pluck(:webhook_type)).not_to include("contract_wallet_transaction.payment_failure")
      end
    end
  end

  context "when the customer pays through a payment link" do
    before do
      allow(::Stripe::Checkout::Session).to receive_messages(
        create: {"id" => "cs_purchase", "url" => "https://checkout.stripe.com/c/pay/cs_purchase"},
        retrieve: ::Stripe::Checkout::Session.construct_from(id: "cs_purchase", status: "complete")
      )
      purchase_credits
      stub_stripe_charge("processing")
      api_call { post_with_token(organization, "/api/v1/invoices/#{invoice.id}/payment_url") }
      travel_to(paid_at)
      receive_stripe_event(
        "payment_intent.succeeded", "succeeded", payment_intent_id: "pi_link", metadata: {payment_type: "one-time"}
      )
    end

    it_behaves_like "a purchase settled by its payment"
  end

  context "when the invoice is paid by hand" do
    before do
      purchase_credits
      travel_to(paid_at)
      create_payment(customer, invoice, 9_600)
    end

    it_behaves_like "a purchase settled by its payment"
  end

  context "when a payment request collects the overdue invoice" do
    before do
      purchase_credits
      travel_to(paid_at)
      perform_overdue_balance_update
    end

    def request_payment
      api_call do
        post_with_token(organization, "/api/v1/payment_requests", {payment_request: {
          external_customer_id: "acme", lago_invoice_ids: [invoice.id]
        }})
      end[:payment_request]
    end

    context "when the charge succeeds" do
      before do
        stub_stripe_charge("succeeded")
        request_payment
      end

      it_behaves_like "a purchase settled by its payment"
    end

    context "when Stripe is waiting for the customer to authenticate" do
      before do
        stub_stripe_payment_method
        stub_request(:post, "https://api.stripe.com/v1/payment_intents").and_return(
          status: 200, body: get_stripe_fixtures("payment_intent_requires_action_response.json", version: "2025-04-30.basil")
        )
      end

      it "keeps the credits pending while the payment requires action" do
        request_payment

        expect(fetch_invoice).to include(payment_status: "pending")
        expect(fetch_transaction).to include(status: "pending")
        expect(webhooks_sent.pluck(:webhook_type)).to include("payment.requires_action")
        expect(webhooks_sent.pluck(:webhook_type)).not_to include("contract_wallet_transaction.payment_failure")
      end
    end

    context "when Stripe returns a card error immediately" do
      let(:decline_fixture) { "payment_intent_card_declined_response.json" }

      before do
        stub_stripe_payment_method
        decline = get_stripe_fixtures(decline_fixture, version: "2025-04-30.basil") do |body|
          body[:error][:payment_intent][:id] = "pi_charge"
        end
        stub_request(:post, "https://api.stripe.com/v1/payment_intents").and_return(status: 402, body: decline)
      end

      shared_examples "a declined payment request" do
        it "reports the refusal once, before the Stripe callback" do
          payment_request = request_payment

          expect(a_request(:post, "https://api.stripe.com/v1/payment_intents")).to have_been_made.once
          expect(fetch_invoice).to include(status: "finalized", payment_status: "failed")
          expect(fetch_transaction).to include(status: "failed")
          expect(webhooks_sent.pluck(:webhook_type)).to include(
            "payment_request.payment_failure", "contract_wallet_transaction.updated"
          )
          expect(webhooks_sent.pluck(:webhook_type)).not_to include("invoice.payment_status_updated")
          failure = webhooks_sent.select { it[:webhook_type] == "contract_wallet_transaction.payment_failure" }.sole
          expect(failure[:contract_wallet_transaction]).to include("lago_id" => wallet_transaction.id, "lago_invoice_id" => invoice.id)

          receive_stripe_event(
            "payment_intent.payment_failed", "requires_payment_method",
            metadata: {lago_payable_type: "PaymentRequest", lago_payable_id: payment_request[:lago_id]}
          )

          webhook_types = webhooks_sent.pluck(:webhook_type)
          expect(webhook_types).not_to include("invoice.payment_status_updated")
          expect(webhook_types.count("contract_wallet_transaction.payment_failure")).to eq(1)
          expect(webhook_types.count("contract_wallet_transaction.updated")).to eq(1)
        end
      end

      it_behaves_like "a declined payment request"

      context "when authentication is required and the provider supports 3DS" do
        let(:decline_fixture) { "payment_intent_authentication_required_response.json" }

        before { customer.stripe_customer.payment_provider.update!(supports_3ds: true) }

        it_behaves_like "a declined payment request"
      end
    end
  end

  context "when the payment status of the invoice is updated" do
    before do
      purchase_credits
      travel_to(paid_at)
      update_invoice(invoice, {payment_status: "succeeded"})
    end

    it_behaves_like "a purchase settled by its payment"
  end
end
