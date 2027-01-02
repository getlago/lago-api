# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::Payments::CheckoutComService do
  let(:organization) { create(:organization) }
  let(:provider) { create(:checkout_com_provider, organization:, code: "checkout_com_1") }
  let(:customer) do
    create(:customer, organization:, payment_provider: "checkout_com", payment_provider_code: "checkout_com_1",
      email: "customer@example.com", country: "US")
  end
  let(:provider_customer) do
    create(:checkout_com_customer, customer:, organization:, payment_provider: provider)
  end
  let(:invoice) { create(:invoice, organization:, customer:, currency: "USD") }
  let(:payable) do
    create(:payment_request, organization:, customer:, amount_cents: 200, amount_currency: "USD", invoices: [invoice])
  end
  let(:api_client) { instance_double(PaymentProviders::CheckoutCom::ApiClient) }

  before do
    provider
    provider_customer
    allow(PaymentProviders::CheckoutCom::ApiClient).to receive(:new).and_return(api_client)
  end

  describe ".call(:generate_payment_url)" do
    it "creates a hosted payment page for the payment request" do
      allow(api_client).to receive(:post).and_return(
        {"id" => "hpp_123", "_links" => {"redirect" => {"href" => "https://pay.checkout.com/hpp_123"}}}
      )

      result = described_class.call(:generate_payment_url, payable)

      expect(result).to be_success
      expect(result.payment_url).to eq("https://pay.checkout.com/hpp_123")
      expect(api_client).to have_received(:post).with(
        "/hosted-payments",
        hash_including(metadata: hash_including(lago_payable_id: payable.id, lago_payable_type: "PaymentRequest"))
      )
    end
  end

  describe ".call(:update_payment_status)" do
    let(:checkout_com_payment) do
      PaymentProviders::CheckoutComProvider::CheckoutComPayment.new(
        id: "pay_123",
        status: "Captured",
        metadata: {lago_payable_id: payable.id, lago_payable_type: "PaymentRequest"},
        source_id: "src_123",
        provider_customer_id: provider_customer.provider_customer_id
      )
    end

    it "settles the payment request and stores the card" do
      result = described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        status: "Captured",
        amount_cents: payable.total_amount_cents,
        checkout_com_payment:
      )

      expect(result).to be_success
      expect(result.payment.payable_payment_status).to eq("succeeded")
      expect(payable.reload.payment_status).to eq("succeeded")
      expect(customer.payment_methods.find_by(provider_method_id: "src_123")).to be_present
    end
  end
end
