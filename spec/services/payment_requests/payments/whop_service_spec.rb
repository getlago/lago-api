# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::Payments::WhopService do
  let_it_be(:organization) { create(:organization) }
  let(:whop_provider) { create(:whop_provider, organization:) }
  let(:customer) { create(:customer, organization:, payment_provider: "whop", payment_provider_code: whop_provider.code) }
  let(:invoice) { create(:invoice, organization:, customer:, total_amount_cents: 4_000, currency: "USD", status: :finalized, payment_status: :pending) }
  let(:payment_request) do
    create(:payment_request, organization:, customer:, amount_cents: 4_000, amount_currency: "USD", invoices: [invoice])
  end

  describe "#generate_payment_url" do
    subject(:result) { described_class.call(:generate_payment_url, payment_request) }

    before do
      stub_request(:post, "https://api.whop.com/api/v1/checkout_configurations")
        .to_return(status: 200, body: File.read("spec/fixtures/whop/checkout_configuration.json"))
    end

    it "returns a Whop checkout link for the payment request" do
      expect(result).to be_success
      expect(result.payment_url).to eq("https://whop.com/checkout/ch_Lago1234567890")

      expect(WebMock).to have_requested(:post, "https://api.whop.com/api/v1/checkout_configurations").with(body: hash_including(
        "variant" => hash_including("currency" => "usd", "initial_price" => 40.0),
        "metadata" => hash_including("lago_payable_id" => payment_request.id, "lago_payable_type" => "PaymentRequest")
      ))
    end
  end

  describe "#update_payment_status" do
    subject(:result) do
      described_class.call(:update_payment_status, payment_provider: whop_provider, payment:, whop_payment_id: "pay_1", status:,
        amount_cents: 4_000, currency: "USD", metadata: {"lago_payable_id" => payment_request.id})
    end

    let(:whop_customer) { create(:whop_customer, customer:, payment_provider: whop_provider) }
    let(:payment) do
      create(:payment, payable: payment_request, payment_provider: whop_provider, payment_provider_customer: whop_customer,
        amount_cents: 4_000, amount_currency: "USD", status: "pending", payable_payment_status: "processing")
    end

    context "when Whop is still collecting" do
      let(:status) { "pending" }

      it "keeps the request and its invoices pending and out of dunning" do
        payment.update!(payable_payment_status: "pending")

        expect(result).to be_success
        expect(payment_request.reload).to have_attributes(payment_status: "pending", ready_for_payment_processing: false)
        expect(invoice.reload.ready_for_payment_processing).to be(false)
      end
    end

    context "when Whop declined it" do
      let(:status) { "failed" }

      it "fails the request and emails the customer" do
        expect(result).to be_success
        expect(payment_request.reload.payment_status).to eq("failed")
        expect(invoice.reload.payment_status).to eq("failed")
      end
    end

    context "when a charge Lago had failed is collected after the request was paid another way" do
      let(:status) { "paid" }

      before do
        payment.update!(status: "failed", payable_payment_status: "failed")
        payment_request.update!(payment_status: :succeeded)
      end

      it "records it without touching the request, and tells the merchant" do
        expect(result).to be_success
        expect(payment.reload.payable_payment_status).to eq("succeeded")
        expect(SendWebhookJob).to have_been_enqueued
          .with("payment_request.payment_failure", payment_request, hash_including(provider_error: hash_including(error_code: "duplicate_payment")))
      end
    end

    context "when the customer paid a checkout link" do
      let(:payment) { nil }
      let(:status) { "paid" }

      before { whop_customer }

      it "records the payment and settles the request" do
        expect { result }.to change(Payment, :count).by(1)
        expect(result.payment).to have_attributes(payable: payment_request, amount_cents: 4_000, payable_payment_status: "succeeded")
        expect(payment_request.reload.payment_status).to eq("succeeded")
        expect(invoice.reload.payment_status).to eq("succeeded")
      end
    end

    it_behaves_like "a failure reported after a manual payment", :payment_request do
      let(:provider) { create(:whop_provider, organization:) }
      let(:report) do
        {
          payment_provider: provider, payment:, whop_payment_id: payment.provider_payment_id, status: "failed",
          amount_cents: 200, currency: "EUR", metadata: {}
        }
      end
    end
  end
end
