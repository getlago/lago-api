# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::CheckoutComService do
  let(:organization) { create(:organization) }
  let(:provider) { create(:checkout_com_provider, organization:, code: "checkout_com_1") }
  let(:customer) do
    create(:customer, organization:, payment_provider: "checkout_com", payment_provider_code: "checkout_com_1",
      email: "customer@example.com", name: "Customer Name")
  end
  let(:provider_customer) do
    create(:checkout_com_customer, customer:, organization:, payment_provider: provider,
      provider_customer_id: nil)
  end
  let(:api_client) { instance_double(PaymentProviders::CheckoutCom::ApiClient) }

  before do
    provider
    allow(PaymentProviders::CheckoutCom::ApiClient).to receive(:new).and_return(api_client)
  end

  describe ".call(:create)" do
    it "creates the customer on Checkout.com and stores its id" do
      allow(api_client).to receive(:post).and_return({"id" => "cus_created"})

      result = described_class.call(:create, provider_customer)

      expect(result).to be_success
      expect(provider_customer.reload.provider_customer_id).to eq("cus_created")
      expect(api_client).to have_received(:post).with(
        "/customers",
        hash_including(email: "customer@example.com", name: "Customer Name")
      )
    end

    it "reuses the existing Checkout.com customer when the email already exists" do
      allow(api_client).to receive(:post).and_raise(
        LagoHttpClient::HttpError.new(422, {error_codes: ["customer_email_already_exists"]}.to_json, nil)
      )
      allow(api_client).to receive(:get).and_return({"id" => "cus_existing"})

      result = described_class.call(:create, provider_customer)

      expect(result).to be_success
      expect(provider_customer.reload.provider_customer_id).to eq("cus_existing")
    end
  end

  describe ".call(:generate_checkout_url)" do
    it "is not supported" do
      result = described_class.call(:generate_checkout_url, provider_customer)

      expect(result).not_to be_success
    end
  end

  describe ".call(:update_payment_method)" do
    it "stores the payment method as default and remembers the payment" do
      result = described_class.call(
        :update_payment_method,
        checkout_com_customer: provider_customer,
        provider_method_id: "src_123",
        provider_payment_id: "pay_123",
        card_details: {type: "card", last4: "4242", brand: "Visa"}
      )

      expect(result).to be_success
      expect(result.payment_method.provider_method_id).to eq("src_123")
      expect(result.payment_method.is_default).to be(true)
      expect(result.payment_method.details).to include("last4" => "4242")
      expect(provider_customer.reload.previous_payment_id).to eq("pay_123")
    end
  end
end
