# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::WhopService do
  let_it_be(:organization) { create(:organization) }
  let(:whop_provider) { create(:whop_provider, organization:, account_id: "biz_Lago1234567890", success_redirect_url: "https://example.com/done") }
  let(:customer) { create(:customer, organization:, payment_provider: "whop", payment_provider_code: whop_provider.code) }
  let(:invoice) do
    create(:invoice, organization:, customer:, total_amount_cents: 2_500, currency: "EUR", number: "ACME-001", status: :finalized, payment_status: :pending)
  end
  let(:checkout_configurations_url) { "https://api.whop.com/api/v1/checkout_configurations" }

  describe "#generate_payment_url" do
    subject(:result) { described_class.call(:generate_payment_url, invoice, payment_intent) }

    let(:payment_intent) { create(:payment_intent, invoice:, organization:) }

    before do
      stub_request(:post, checkout_configurations_url).to_return(status: 200, body: File.read("spec/fixtures/whop/checkout_configuration.json"))
    end

    it "returns a Whop checkout link for what the invoice owes, and its id to expire it" do
      expect(result).to be_success
      expect(result.payment_url).to eq("https://whop.com/checkout/ch_Lago1234567890")
      expect(result.provider_session_id).to eq("ch_Lago1234567890")

      expect(WebMock).to have_requested(:post, checkout_configurations_url).with(body: hash_including(
        "account_id" => "biz_Lago1234567890",
        "mode" => "payment",
        "redirect_url" => "https://example.com/done",
        "variant" => hash_including("currency" => "eur", "billing_type" => "one_time", "initial_price" => 25.0),
        "metadata" => {
          "lago_payable_id" => invoice.id,
          "lago_payable_type" => "Invoice",
          "lago_customer_id" => customer.id,
          "lago_organization_id" => organization.id,
          "lago_payment_provider_id" => whop_provider.id
        }
      ))
    end

    context "when the invoice had a link before" do
      let!(:previous_intent) { create(:payment_intent, :expired, invoice:, organization:, provider_session_id: "ch_Old1234567890") }

      before { stub_request(:delete, "#{checkout_configurations_url}/ch_Old1234567890").to_return(status: 200, body: "{}") }

      it "deletes it on Whop, as Whop keeps a link payable until then" do
        expect(result).to be_success
        expect(WebMock).to have_requested(:delete, "#{checkout_configurations_url}/ch_Old1234567890")
        expect(previous_intent.reload.provider_session_id).to be_nil
      end

      context "when this request is late and a newer link is active" do
        let(:payment_intent) { create(:payment_intent, :expired, invoice:, organization:) }
        let!(:newer_intent) { create(:payment_intent, invoice:, organization:, provider_session_id: "ch_New1234567890") }

        it "keeps the newer link" do
          expect(result).to be_success
          expect(WebMock).to have_requested(:delete, "#{checkout_configurations_url}/ch_Old1234567890")
          expect(WebMock).not_to have_requested(:delete, "#{checkout_configurations_url}/ch_New1234567890")
          expect(newer_intent.reload.provider_session_id).to eq("ch_New1234567890")
        end
      end
    end

    context "when Whop refuses the request" do
      before { stub_request(:post, checkout_configurations_url).to_return(status: 400, body: "{}") }

      it "returns a third party failure" do
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error.third_party).to eq("Whop")
      end
    end
  end

  describe "#expire_payment_url" do
    subject(:result) { described_class.call(:expire_payment_url, invoice, payment_intent) }

    let(:payment_intent) { create(:payment_intent, invoice:, organization:, provider_session_id: "ch_Lago1234567890") }

    before { stub_request(:delete, "#{checkout_configurations_url}/ch_Lago1234567890").to_return(status: 200, body: "{}") }

    it "deletes the checkout link on Whop" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:delete, "#{checkout_configurations_url}/ch_Lago1234567890")
    end

    context "when the link is already gone" do
      before { stub_request(:delete, "#{checkout_configurations_url}/ch_Lago1234567890").to_return(status: 404, body: "{}") }

      it "succeeds" do
        expect(result).to be_success
      end
    end
  end

  describe "#update_payment_status" do
    subject(:result) do
      described_class.call(:update_payment_status, payment_provider: whop_provider, payment: nil, whop_payment_id: "pay_1", status:,
        amount_cents:, currency:, metadata: {"lago_payable_id" => invoice.id})
    end

    let(:status) { "paid" }
    let(:amount_cents) { 2_500 }
    let(:currency) { "EUR" }

    before { create(:whop_customer, customer:, payment_provider: whop_provider) }

    context "when the customer paid a checkout link" do
      it "records the payment on the invoice" do
        expect { result }.to change(Payment, :count).by(1)

        expect(result.payment).to have_attributes(
          payable: invoice,
          provider_payment_id: "pay_1",
          amount_cents: 2_500,
          payable_payment_status: "succeeded",
          payment_provider_customer_id: customer.whop_customer.id
        )
        expect(invoice.reload).to have_attributes(payment_status: "succeeded", total_paid_amount_cents: 2_500)
      end
    end

    context "when the invoice was paid another way meanwhile" do
      before { invoice.update!(payment_status: :succeeded) }

      it "still records the money Whop collected so it can be refunded, and tells the merchant" do
        expect { result }.to change(Payment, :count).by(1)
        expect(result.payment).to have_attributes(payable_payment_status: "succeeded", amount_cents: 2_500)
        expect(SendWebhookJob).not_to have_been_enqueued.with("payment.succeeded", anything)
        expect(SendWebhookJob).to have_been_enqueued
          .with("invoice.payment_failure", invoice, hash_including(provider_error: hash_including(error_code: "duplicate_payment")))
      end
    end

    context "when Whop collected less than the invoice owes" do
      let(:amount_cents) { 1_000 }

      it "records nothing and reports the mismatch" do
        expect { result }.not_to change(Payment, :count)
        expect(invoice.reload.payment_status).to eq("pending")
        expect(SendWebhookJob).to have_been_enqueued.with("invoice.payment_failure", invoice, hash_including(provider_error: hash_including(error_code: "amount_mismatch")))
      end
    end

    context "when Whop collected more than the invoice owes" do
      let(:amount_cents) { 3_000 }

      it "settles the invoice and reports the excess" do
        expect(result.payment.amount_cents).to eq(2_500)
        expect(invoice.reload.payment_status).to eq("succeeded")
        expect(SendWebhookJob).to have_been_enqueued
          .with("invoice.payment_failure", invoice, hash_including(provider_error: hash_including(error_code: "overpayment")))
      end
    end

    context "when another delivery of the same payment recorded it meanwhile" do
      let!(:recorded) do
        create(:payment, payable: invoice, payment_provider: whop_provider, provider_payment_id: "pay_1", payable_payment_status: "succeeded")
      end

      it "returns the payment the other delivery recorded" do
        expect(result.payment).to eq(recorded)
        expect(Payment.where(provider_payment_id: "pay_1").count).to eq(1)
        expect(invoice.reload.payment_attempts).to eq(0)
      end
    end

    context "when Whop collected another currency" do
      let(:currency) { "USD" }

      it "records nothing" do
        expect { result }.not_to change(Payment, :count)
      end
    end

    context "when the checkout attempt failed" do
      let(:status) { "failed" }

      it "records nothing, as the buyer retries on the same page" do
        expect { result }.not_to change(Payment, :count)
      end
    end
  end
end
