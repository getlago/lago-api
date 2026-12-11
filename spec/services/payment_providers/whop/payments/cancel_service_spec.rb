# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Payments::CancelService do
  subject(:result) { described_class.call(payment:) }

  let(:whop_provider) { create(:whop_provider) }
  let(:payment) do
    create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_1", status: "open", payable_payment_status: "processing")
  end
  let(:payment_url) { "https://api.whop.com/api/v1/payments/pay_1" }
  let(:voidable) { true }

  before do
    stub_request(:get, payment_url).to_return(status: 200, body: {id: "pay_1", status: "open", voidable:}.to_json)
    stub_request(:post, "#{payment_url}/void").to_return(status: 200, body: {id: "pay_1", status: "void"}.to_json)
  end

  it "voids the payment on Whop and fails it in Lago" do
    expect(result).to be_success
    expect(WebMock).to have_requested(:post, "#{payment_url}/void")
    expect(payment.reload).to have_attributes(status: "void", payable_payment_status: "failed")
  end

  context "when Whop no longer lets it go" do
    let(:voidable) { false }

    it "leaves it to its webhook" do
      expect(result).to be_success
      expect(WebMock).not_to have_requested(:post, "#{payment_url}/void")
      expect(payment.reload.payable_payment_status).to eq("processing")
    end
  end

  context "when Whop refuses the void" do
    before { stub_request(:post, "#{payment_url}/void").to_return(status: 403, body: "{}") }

    it "leaves the payment as it is" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("processing")
    end
  end

  context "when Whop is unavailable" do
    before { stub_request(:get, payment_url).to_return(status: 503, body: "{}") }

    it "raises a connection error so the caller retries" do
      expect { result }.to raise_error(Invoices::Payments::ConnectionError)
    end
  end
end
