# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::WhopService do
  let_it_be(:organization) { create(:organization) }
  let(:whop_provider) { create(:whop_provider, organization:, account_id: "biz_Lago1234567890", success_redirect_url: "https://example.com/done") }
  let(:customer) { create(:customer, organization:, currency: "USD", payment_provider: "whop", payment_provider_code: whop_provider.code) }
  let(:whop_customer) { create(:whop_customer, customer:, payment_provider: whop_provider, provider_customer_id:) }
  let(:provider_customer_id) { nil }

  describe "#create" do
    subject(:result) { described_class.call(:create, whop_customer) }

    context "with an existing Whop member" do
      let(:provider_customer_id) { "mber_Lago1234567890" }
      let(:payment_methods) { File.read("spec/fixtures/whop/payment_methods.json") }

      before do
        stub_request(:get, "https://api.whop.com/api/v1/payment_methods")
          .with(query: hash_including("member_id" => "mber_Lago1234567890"))
          .to_return(status: 200, body: payment_methods)
      end

      it "takes the member's most recent usable payment method as default, with its card" do
        expect(result).to be_success
        expect(customer.payment_methods.sole).to have_attributes(
          provider_method_id: "payt_Lago1234567890",
          provider_method_type: "card",
          payment_provider_customer_id: whop_customer.id,
          is_default: true,
          details: {"type" => "card", "last4" => "4242", "brand" => "visa", "expiration_month" => 12, "expiration_year" => 2030}
        )
      end

      context "when Whop refuses the lookup" do
        before do
          stub_request(:get, "https://api.whop.com/api/v1/payment_methods")
            .with(query: hash_including("member_id" => "mber_Lago1234567890"))
            .to_return(status: 403, body: "{}")
        end

        it "returns a third party failure" do
          expect(result.error).to be_a(BaseService::ThirdPartyFailure)
          expect(SendWebhookJob).to have_been_enqueued.with("customer.payment_provider_error", customer, provider_error: hash_including(error_code: "403"))
        end
      end
    end
  end

  describe "#generate_checkout_url" do
    it "is not offered yet" do
      result = described_class.call(:generate_checkout_url, whop_customer)

      expect(result.error.code).to eq("feature_not_supported")
    end
  end

  describe "#attach_payment_method" do
    subject(:result) do
      described_class.call(:attach_payment_method, whop_customer, member_id:, payment_method_id: "payt_New1234567890", payment_instrument:)
    end

    let(:member_id) { "mber_Lago1234567890" }
    let(:payment_instrument) do
      {"payment_method_type" => "card", "card" => {"brand" => "visa", "last4" => "4242", "exp_month" => 12, "exp_year" => 2030}}
    end

    it "connects the customer and saves the method as default with its card" do
      expect(result).to be_success
      expect(whop_customer.reload.provider_customer_id).to eq("mber_Lago1234567890")
      expect(result.payment_method).to have_attributes(
        provider_method_id: "payt_New1234567890",
        provider_method_type: "card",
        is_default: true,
        details: {"type" => "card", "last4" => "4242", "brand" => "visa", "expiration_month" => 12, "expiration_year" => 2030}
      )
      expect(SendWebhookJob).to have_been_enqueued.with("customer.payment_provider_created", customer)
    end

    context "when the method was discarded" do
      let(:provider_customer_id) { "mber_Lago1234567890" }

      before do
        create(:payment_method, customer:, payment_provider_customer: whop_customer, provider_method_id: "payt_New1234567890").discard!
      end

      it "does not bring it back" do
        expect(result).to be_success
        expect(customer.payment_methods).to be_empty
      end
    end

    context "when the method is already known" do
      before do
        create(:payment_method, customer:, payment_provider_customer: whop_customer, provider_method_id: "payt_New1234567890", is_default: false)
        create(:payment_method, customer:, payment_provider_customer: whop_customer, provider_method_id: "payt_Picked", is_default: true)
      end

      let(:provider_customer_id) { "mber_Lago1234567890" }

      it "keeps the default the customer has" do
        expect(result).to be_success
        expect(customer.payment_methods.find_by(is_default: true).provider_method_id).to eq("payt_Picked")
        expect(SendWebhookJob).not_to have_been_enqueued.with("customer.payment_provider_created", customer)
      end
    end

    context "when another member completed the setup" do
      let(:provider_customer_id) { "mber_Old1234567890" }
      let!(:old_method) { create(:payment_method, customer:, payment_provider_customer: whop_customer, provider_method_id: "payt_Old") }

      it "moves the customer to that member and discards the old member's methods" do
        expect(result).to be_success
        expect(whop_customer.reload.provider_customer_id).to eq("mber_Lago1234567890")
        expect(old_method.reload).to be_discarded
        expect(customer.payment_methods.sole.provider_method_id).to eq("payt_New1234567890")
      end
    end
  end
end
