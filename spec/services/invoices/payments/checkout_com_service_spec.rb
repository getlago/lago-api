# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::CheckoutComService do
  let(:organization) { create(:organization) }
  let(:provider) { create(:checkout_com_provider, organization:, code: "checkout_com_1") }
  let(:customer) do
    create(:customer, organization:, payment_provider: "checkout_com", payment_provider_code: "checkout_com_1",
      email: "customer@example.com", country: "US")
  end
  let(:provider_customer) do
    create(:checkout_com_customer, customer:, organization:, payment_provider: provider,
      provider_customer_id: nil)
  end
  let(:invoice) do
    create(:invoice, organization:, customer:, total_amount_cents: 1000, total_paid_amount_cents: 0,
      currency: "USD", ready_for_payment_processing: true)
  end
  let(:api_client) { instance_double(PaymentProviders::CheckoutCom::ApiClient) }

  before do
    provider
    provider_customer
    allow(PaymentProviders::CheckoutCom::ApiClient).to receive(:new).and_return(api_client)
  end

  describe ".call(:generate_payment_url)" do
    let(:payment_intent) { create(:payment_intent, invoice:, organization:) }

    before do
      allow(api_client).to receive(:post).and_return(
        {"id" => "hpp_123", "_links" => {"redirect" => {"href" => "https://pay.checkout.com/hpp_123"}}}
      )
    end

    it "creates a hosted payment page that stores the card for recurring payments" do
      result = described_class.call(:generate_payment_url, invoice, payment_intent)

      expect(result).to be_success
      expect(result.payment_url).to eq("https://pay.checkout.com/hpp_123")
      expect(result.provider_session_id).to eq("hpp_123")
      expect(api_client).to have_received(:post).with(
        "/hosted-payments",
        hash_including(
          amount: invoice.total_due_amount_cents,
          currency: "USD",
          payment_type: "Recurring",
          metadata: hash_including(lago_payable_id: invoice.id, lago_payable_type: "Invoice")
        )
      )
    end

    context "when Checkout.com rejects the request" do
      before do
        allow(api_client).to receive(:post).and_raise(
          LagoHttpClient::HttpError.new(422, {error_codes: ["currency_invalid"]}.to_json, nil)
        )
      end

      it "returns a third party failure" do
        result = described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      end
    end
  end

  describe ".call(:update_payment_status)" do
    let(:checkout_com_payment) do
      PaymentProviders::CheckoutComProvider::CheckoutComPayment.new(
        id: "pay_123",
        status:,
        metadata: {lago_payable_id: invoice.id, lago_payable_type: "Invoice"},
        source_id: "src_123",
        provider_customer_id: "cus_123",
        card_details: {type: "card", last4: "4242", brand: "Visa"}
      )
    end
    let(:status) { "Captured" }

    it "creates the payment, settles the invoice and stores the card" do
      result = described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        status:,
        amount_cents: 1000,
        checkout_com_payment:
      )

      expect(result).to be_success
      expect(result.payment.provider_payment_id).to eq("pay_123")
      expect(result.payment.payable_payment_status).to eq("succeeded")
      expect(result.invoice.reload).to have_attributes(
        payment_status: "succeeded",
        ready_for_payment_processing: false,
        total_paid_amount_cents: 1000
      )
      expect(provider_customer.reload.provider_customer_id).to eq("cus_123")
      expect(provider_customer.previous_payment_id).to eq("pay_123")
      expect(customer.payment_methods.find_by(provider_method_id: "src_123")).to be_present
    end

    it "is idempotent for a repeated capture webhook" do
      2.times do
        described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          status:,
          amount_cents: 1000,
          checkout_com_payment:
        )
      end

      expect(invoice.payments.where(provider_payment_id: "pay_123").count).to eq(1)
      expect(invoice.reload.total_paid_amount_cents).to eq(1000)
    end

    it "does not downgrade a settled payment when an approval arrives after the capture" do
      described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        status:,
        amount_cents: 1000,
        checkout_com_payment:
      )

      result = described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        status: "Authorized",
        amount_cents: 1000,
        checkout_com_payment:
      )

      expect(result).to be_success
      expect(result.payment.reload.payable_payment_status).to eq("succeeded")
      expect(invoice.reload.payment_status).to eq("succeeded")
    end

    context "when the payment is declined" do
      let(:status) { "Declined" }

      it "marks the invoice payment as failed without storing the card" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          status:,
          amount_cents: 1000,
          checkout_com_payment:
        )

        expect(result).to be_success
        expect(result.payment.payable_payment_status).to eq("failed")
        expect(invoice.reload.payment_status).to eq("failed")
        expect(customer.payment_methods.find_by(provider_method_id: "src_123")).to be_nil
      end
    end
  end
end
