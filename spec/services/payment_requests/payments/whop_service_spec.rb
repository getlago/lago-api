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
  end
end
