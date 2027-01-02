# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CheckoutCom::Payments::CreateService do
  subject(:create_service) do
    described_class.new(payment:, reference: "invoice-123", metadata: {lago_invoice_id: invoice.id})
  end

  let(:organization) { create(:organization) }
  let(:customer) do
    create(:customer, organization:, payment_provider: "checkout_com", payment_provider_code: provider.code)
  end
  let(:provider) { create(:checkout_com_provider, organization:) }
  let(:provider_customer) do
    create(:checkout_com_customer, customer:, organization:, payment_provider: provider).tap do |record|
      record.previous_payment_id = "pay_previous"
      record.save!
    end
  end
  let(:invoice) { create(:invoice, organization:, customer:, currency: "USD") }
  let(:payment_method) do
    create(:payment_method, customer:, organization:, payment_provider: provider,
      payment_provider_customer: provider_customer, provider_method_id: "src_stored_card", is_default: true)
  end
  let(:payment) do
    create(:payment, organization:, customer:, payable: invoice, payment_provider: provider,
      payment_provider_customer: provider_customer, payment_method:, amount_cents: 1000, amount_currency: "USD")
  end
  let(:api_client) { instance_double(PaymentProviders::CheckoutCom::ApiClient) }

  before do
    allow(PaymentProviders::CheckoutCom::ApiClient).to receive(:new).with(provider).and_return(api_client)
  end

  describe "#call" do
    context "when the merchant-initiated payment is captured" do
      before do
        allow(api_client).to receive(:post).and_return(
          {"id" => "pay_new", "status" => "Captured", "source" => {"id" => "src_stored_card"}}
        )
      end

      it "charges the stored card as a recurring merchant-initiated payment" do
        result = create_service.call

        expect(result).to be_success
        expect(result.payment.provider_payment_id).to eq("pay_new")
        expect(result.payment.status).to eq("Captured")
        expect(result.payment.payable_payment_status).to eq("succeeded")
        expect(api_client).to have_received(:post).with(
          "/payments",
          hash_including(
            source: {type: "id", id: "src_stored_card"},
            amount: 1000,
            currency: "USD",
            capture: true,
            payment_type: "Recurring",
            merchant_initiated: true,
            previous_payment_id: "pay_previous"
          ),
          idempotency_key: "payment-#{payment.id}"
        )
        expect(provider_customer.reload.previous_payment_id).to eq("pay_new")
      end
    end

    context "when the payment is declined" do
      before do
        allow(api_client).to receive(:post).and_return(
          {"id" => "pay_declined", "status" => "Declined", "source" => {"id" => "src_stored_card"}}
        )
      end

      it "marks the payment as failed" do
        result = create_service.call

        expect(result).to be_success
        expect(result.payment.payable_payment_status).to eq("failed")
      end
    end

    context "when Checkout.com rejects the request" do
      before do
        allow(api_client).to receive(:post).and_raise(
          LagoHttpClient::HttpError.new(422, {error_codes: ["payment_source_invalid"]}.to_json, URI("https://example.com"))
        )
      end

      it "fails the payment and returns a service failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error.code).to eq("checkout_com_error")
        expect(payment.reload.payable_payment_status).to eq("failed")
      end
    end

    context "when there is no stored payment method" do
      let(:payment) do
        create(:payment, organization:, customer:, payable: invoice, payment_provider: provider,
          payment_provider_customer: provider_customer, amount_cents: 1000, amount_currency: "USD")
      end

      it "fails without calling Checkout.com" do
        allow(api_client).to receive(:post)

        result = create_service.call

        expect(result).not_to be_success
        expect(api_client).not_to have_received(:post)
      end
    end
  end
end
