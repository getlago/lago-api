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

  # No flow leaves a finalized purchase unpaid yet: these records stand in for a top-up.
  let(:invoice) do
    create(
      :invoice, :credit_purchase, organization:, customer:, currency: "EUR", status: :finalized, number: "ACM-8924-001-001",
      issuing_date: purchased_at.to_date, payment_due_date: purchased_at.to_date, ready_for_payment_processing: true,
      fees_amount_cents: 8_000, taxes_amount_cents: 1_600, total_amount_cents: 9_600 # 8_000 + 20% of the wallet tax
    )
  end
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice:,
      invoice_requires_successful_payment: false, purchase_amount_cents: 8_000, credit_amount_cents: 10_000
    )
  end
  let(:fee) { create(:credit_purchase_fee, organization:, invoice:, wallet_transaction:, amount_cents: 8_000, taxes_amount_cents: 1_600) }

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
    fee
    Invoices::Payments::CreateService.call_async(invoice:)
    perform_all_enqueued_jobs
  end

  def stub_stripe_charge(status)
    setup_stripe_for(customer:)
    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/customers/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("customer_retrieve_response.json"))
    stub_request(:get, %r{\Ahttps://api\.stripe\.com/v1/(customers/[^/]+/)?payment_methods/[^/]+\z})
      .and_return(status: 200, body: get_stripe_fixtures("retrieve_payment_method_response.json"))
    stub_request(:post, "https://api.stripe.com/v1/payment_intents")
      .and_return(status: 200, body: {id: "pi_charge", object: "payment_intent", status:, amount: 9_600, currency: "eur"}.to_json)
  end

  def receive_stripe_event(type, status, payment_intent_id: "pi_charge", metadata: {})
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
    perform_all_enqueued_jobs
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
        total_amount_cents: 9_600,
        payment_status: "succeeded"
      )
      expect(webhooks_sent.pluck(:webhook_type)).to include("invoice.payment_status_updated")
      expect(webhooks_sent.pluck(:webhook_type)).not_to include("invoice.paid_credit_added")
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
      end
    end

    context "when the charge is refused" do
      before { receive_stripe_event("payment_intent.payment_failed", "requires_payment_method") }

      it "fails the credits and leaves the invoice finalized" do
        expect(fetch_transaction).to include(lago_id: wallet_transaction.id, status: "failed")
        expect(fetch_wallet).to include(balance_cents: 0)
        expect(fetch_invoice).to include(status: "finalized", number: "ACM-8924-001-001", payment_status: "failed")
      end

      context "when the invoice is paid later" do
        before { create_payment(customer, invoice, 9_600) }

        it_behaves_like "a purchase settled by its payment"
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
      stub_stripe_charge("succeeded")
      travel_to(paid_at)
      perform_overdue_balance_update
      api_call do
        post_with_token(organization, "/api/v1/payment_requests", {payment_request: {
          external_customer_id: "acme", lago_invoice_ids: [invoice.id]
        }})
      end
    end

    it_behaves_like "a purchase settled by its payment"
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
