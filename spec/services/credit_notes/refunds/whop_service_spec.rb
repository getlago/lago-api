# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::Refunds::WhopService do
  let_it_be(:organization) { create(:organization) }
  let(:whop_provider) { create(:whop_provider, organization:) }
  let(:customer) { create(:customer, organization:, payment_provider: "whop", payment_provider_code: whop_provider.code) }
  let(:whop_customer) { create(:whop_customer, customer:, payment_provider: whop_provider, provider_customer_id: "mber_Lago1234567890") }
  let(:invoice) { create(:invoice, organization:, customer:, currency: "USD", total_amount_cents: 10_000, payment_status: :succeeded) }
  let(:credit_note) do
    create(:credit_note, customer:, invoice:, refund_amount_cents: 4_000, refund_amount_currency: "USD", refund_status: :pending)
  end
  let(:payment) do
    create(:payment, payable: invoice, payment_provider: whop_provider, payment_provider_customer: whop_customer,
      amount_cents: 10_000, amount_currency: "USD", provider_payment_id: "pay_Lago1234567890", payable_payment_status: "succeeded")
  end
  let(:payment_url) { "https://api.whop.com/api/v1/payments/pay_Lago1234567890" }
  let(:whop_payment) { JSON.parse(File.read("spec/fixtures/whop/payment.json")) }
  let(:whop_refund) do
    JSON.parse(File.read("spec/fixtures/whop/refund.json")).deep_merge(
      "metadata" => {"lago_credit_note_id" => credit_note.id, "lago_invoice_id" => invoice.id, "lago_payment_provider_id" => whop_provider.id}
    )
  end

  before { payment }

  describe "#create" do
    subject(:result) { described_class.new(credit_note).create }

    before do
      stub_request(:get, payment_url).to_return(status: 200, body: whop_payment.to_json)
      stub_request(:post, "#{payment_url}/refund").to_return(status: 200, body: whop_payment.to_json)
      stub_request(:get, "https://api.whop.com/api/v1/refunds")
        .with(query: {payment_id: "pay_Lago1234567890", first: "100"})
        .to_return(status: 200, body: {data: [whop_refund], page_info: {}}.to_json)
    end

    it "refunds the payment on Whop, once, and records the refund" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:post, "#{payment_url}/refund").with(
        headers: {"Idempotency-Key" => "refund-#{credit_note.id}"},
        body: {
          partial_amount: 40.0,
          metadata: {lago_credit_note_id: credit_note.id, lago_invoice_id: invoice.id, lago_payment_provider_id: whop_provider.id}
        }
      )
      expect(result.refund).to have_attributes(
        provider_refund_id: "rf_Lago1234567890", status: "pending", amount_cents: 4_000, amount_currency: "USD", payment:
      )
      expect(credit_note.reload.refund_status).to eq("pending")
    end

    context "when the account settles in another currency" do
      let(:whop_payment) do
        super().merge("currency" => "eur", "total" => {"amount" => "92.00", "currency" => "eur"},
          "presentment_total" => {"amount" => "100.00", "currency" => "usd"})
      end

      it "states the refund in the settlement currency at the payment's own rate" do
        expect(result).to be_success
        expect(WebMock).to have_requested(:post, "#{payment_url}/refund").with(body: hash_including(partial_amount: 36.8))
      end
    end

    context "when Whop refunded at once" do
      let(:whop_refund) { super().merge("status" => "succeeded") }

      it "marks the credit note refunded" do
        expect(result).to be_success
        expect(credit_note.reload).to have_attributes(refund_status: "succeeded", refunded_at: be_present)
      end
    end

    context "when Whop refuses the refund" do
      before { stub_request(:post, "#{payment_url}/refund").to_return(status: 400, body: {error: {message: "Not refundable"}}.to_json) }

      it "fails the credit note refund and tells the merchant" do
        expect(result).to be_success
        expect(credit_note.reload.refund_status).to eq("failed")
        expect(SendWebhookJob).to have_been_enqueued.with("credit_note.refund_failure", credit_note, hash_including(:provider_error))
      end
    end

    context "when Whop cannot be reached" do
      before { stub_request(:post, "#{payment_url}/refund").to_return(status: 503, body: "{}") }

      it "raises so the job retries with the same idempotency key" do
        expect { result }.to raise_error(LagoHttpClient::HttpError)
        expect(credit_note.reload.refund_status).to eq("pending")
      end
    end

    context "when the credit note refunds nothing" do
      let(:credit_note) { create(:credit_note, customer:, invoice:, refund_amount_cents: 0, credit_amount_cents: 4_000) }

      it "does not call Whop" do
        expect(result).to be_success
        expect(WebMock).not_to have_requested(:post, "#{payment_url}/refund")
      end
    end
  end

  describe "#update_status" do
    subject(:result) { described_class.new.update_status(payment_provider: whop_provider, whop_refund:) }

    let!(:refund) do
      create(:refund, credit_note:, payment:, payment_provider: whop_provider, payment_provider_customer: whop_customer,
        provider_refund_id: "rf_Lago1234567890", status: "pending")
    end

    context "when Whop completed the refund" do
      let(:whop_refund) { super().merge("status" => "succeeded") }

      it "marks the refund and the credit note succeeded" do
        expect(result).to be_success
        expect(refund.reload.status).to eq("succeeded")
        expect(credit_note.reload.refund_status).to eq("succeeded")
      end
    end

    context "when the refund failed" do
      let(:whop_refund) { super().merge("status" => "failed", "failure_reason" => "expired_or_canceled_card", "failure_message" => "The card was canceled") }

      it "fails the credit note refund and tells the merchant why" do
        expect(result).to be_success
        expect(credit_note.reload.refund_status).to eq("failed")
        expect(SendWebhookJob).to have_been_enqueued.with("credit_note.refund_failure", credit_note,
          hash_including(provider_error: {message: "The card was canceled", error_code: "expired_or_canceled_card"}))
      end
    end

    context "when Lago has not recorded the refund yet" do
      before { refund.destroy! }

      it "returns not found, so the event is tried again" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
      end
    end
  end
end
