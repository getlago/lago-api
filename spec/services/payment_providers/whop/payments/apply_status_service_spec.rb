# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Payments::ApplyStatusService do
  subject(:result) { described_class.call(payment:, whop_payment_id: "pay_1", status:, payable_payment_status:) }

  let(:payment) { create(:payment, status: current_status, payable_payment_status: current_payable_status, provider_payment_id: nil) }
  let(:current_status) { "open" }
  let(:current_payable_status) { "processing" }
  let(:status) { "paid" }
  let(:payable_payment_status) { :succeeded }

  it "applies a new outcome" do
    expect(result.updated).to be(true)
    expect(payment.reload).to have_attributes(status: "paid", payable_payment_status: "succeeded", provider_payment_id: "pay_1")
  end

  context "when the payment already succeeded" do
    let(:current_status) { "paid" }
    let(:current_payable_status) { "succeeded" }
    let(:status) { "failed" }
    let(:payable_payment_status) { :failed }

    it "keeps it succeeded" do
      expect(result.updated).to be(false)
      expect(payment.reload.payable_payment_status).to eq("succeeded")
    end
  end

  context "when the payment failed" do
    let(:current_status) { "failed" }
    let(:current_payable_status) { "failed" }

    it "lets Whop collecting it win" do
      expect(result.updated).to be(true)
      expect(payment.reload.payable_payment_status).to eq("succeeded")
    end

    context "with a report of a payment still processing" do
      let(:status) { "open" }
      let(:payable_payment_status) { :processing }

      it "keeps it failed" do
        expect(result.updated).to be(false)
        expect(payment.reload.payable_payment_status).to eq("failed")
      end
    end
  end

  context "when a voidable payment fails" do
    subject(:result) do
      described_class.call(payment:, whop_payment_id: "pay_1", status: "failed", payable_payment_status: :failed, voidable: true)
    end

    let(:payment) { create(:payment, payment_provider: create(:whop_provider), status: "open", payable_payment_status: "processing") }

    before { stub_request(:post, "https://api.whop.com/api/v1/payments/pay_1/void").to_return(status: 200, body: "{}") }

    it "voids it on Whop before failing it" do
      expect(result.updated).to be(true)
      expect(WebMock).to have_requested(:post, "https://api.whop.com/api/v1/payments/pay_1/void")
      expect(payment.reload.payable_payment_status).to eq("failed")
    end

    context "when Whop refuses the void" do
      before { stub_request(:post, "https://api.whop.com/api/v1/payments/pay_1/void").to_return(status: 403, body: "{}") }

      it "still fails it" do
        expect(result.updated).to be(true)
        expect(payment.reload.payable_payment_status).to eq("failed")
      end
    end

    context "when Whop is unavailable" do
      before { stub_request(:post, "https://api.whop.com/api/v1/payments/pay_1/void").to_return(status: 503, body: "{}") }

      it "raises before failing it, so the job retries" do
        expect { result }.to raise_error(Invoices::Payments::ConnectionError)
        expect(payment.reload.payable_payment_status).to eq("processing")
      end
    end
  end

  context "when the report changes nothing" do
    let(:payment) { create(:payment, status: "paid", payable_payment_status: "succeeded", provider_payment_id: "pay_1") }

    it "skips it" do
      expect(result.updated).to be(false)
    end
  end
end
