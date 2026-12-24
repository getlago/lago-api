# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::WhopService do
  let_it_be(:organization, refind: true) { create(:organization) }
  let(:whop_provider) { create(:whop_provider, organization:, account_id: "biz_Lago1234567890", success_redirect_url: "https://example.com/done") }
  let(:customer) { create(:customer, organization:, currency: "USD", payment_provider: "whop", payment_provider_code: whop_provider.code) }
  let(:whop_customer) { create(:whop_customer, customer:, payment_provider: whop_provider, provider_customer_id:) }
  let(:provider_customer_id) { nil }
  let(:checkout_configurations_url) { "https://api.whop.com/api/v1/checkout_configurations" }

  before do
    create(:webhook_endpoint, organization:)
    stub_request(:post, checkout_configurations_url).to_return(status: 200, body: File.read("spec/fixtures/whop/checkout_configuration.json"))
  end

  describe "#create" do
    subject(:result) { described_class.call(:create, whop_customer) }

    context "without a Whop member" do
      it "creates a setup link where the customer saves a payment method" do
        expect(result).to be_success
        expect(result.checkout_url).to eq("https://whop.com/checkout/ch_Lago1234567890")

        expect(WebMock).to have_requested(:post, checkout_configurations_url).with(body: {
          account_id: "biz_Lago1234567890",
          mode: "setup",
          currency: "usd",
          redirect_url: "https://example.com/done",
          metadata: {lago_customer_id: customer.id, lago_organization_id: organization.id}
        })
        expect(SendWebhookJob).to have_been_enqueued
          .with("customer.checkout_url_generated", customer, checkout_url: "https://whop.com/checkout/ch_Lago1234567890")
        expect(whop_customer.reload.setup_checkout_configuration_id).to eq("ch_Lago1234567890")
      end

      context "when a setup link was sent before" do
        before do
          whop_customer.update!(setup_checkout_configuration_id: "ch_Old1234567890")
          stub_request(:delete, "#{checkout_configurations_url}/ch_Old1234567890").to_return(status: 200, body: "{}")
        end

        it "deletes it on Whop and keeps only the new one" do
          expect(result).to be_success
          expect(WebMock).to have_requested(:delete, "#{checkout_configurations_url}/ch_Old1234567890")
          expect(whop_customer.reload.setup_checkout_configuration_id).to eq("ch_Lago1234567890")
        end
      end
    end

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
        expect(WebMock).not_to have_requested(:post, checkout_configurations_url)
      end

      context "when Lago discarded that method, as when the customer moved to another member and back" do
        before do
          create(:payment_method, customer:, payment_provider_customer: whop_customer, provider_method_id: "payt_Lago1234567890").discard!
        end

        it "sends a setup link, as the customer has no method Lago can charge" do
          expect(result).to be_success
          expect(customer.payment_methods).to be_empty
          expect(result.checkout_url).to eq("https://whop.com/checkout/ch_Lago1234567890")
        end
      end

      context "when the member has no usable method" do
        let(:payment_methods) { {data: [], page_info: {}}.to_json }

        it "sends a setup link instead" do
          expect(result).to be_success
          expect(customer.payment_methods).to be_empty
          expect(result.checkout_url).to eq("https://whop.com/checkout/ch_Lago1234567890")
        end
      end

      context "when Whop refuses the lookup" do
        before do
          stub_request(:get, "https://api.whop.com/api/v1/payment_methods")
            .with(query: hash_including("member_id" => "mber_Lago1234567890"))
            .to_return(status: 403, body: "{}")
        end

        it "returns a third party failure and sends no setup link" do
          expect(result.error).to be_a(BaseService::ThirdPartyFailure)
          expect(WebMock).not_to have_requested(:post, checkout_configurations_url)
          expect(SendWebhookJob).to have_been_enqueued.with("customer.payment_provider_error", customer, provider_error: hash_including(error_code: "403"))
        end
      end
    end
  end

  describe "#generate_checkout_url" do
    subject(:result) { described_class.call(:generate_checkout_url, whop_customer, send_webhook:) }

    let(:send_webhook) { false }

    it "returns the setup link without a webhook" do
      expect(result.checkout_url).to eq("https://whop.com/checkout/ch_Lago1234567890")
      expect(SendWebhookJob).not_to have_been_enqueued
    end

    context "when the link would be sent but the organization has no webhook endpoint" do
      let(:send_webhook) { true }

      before { organization.webhook_endpoints.destroy_all }

      it "creates nothing" do
        expect(result).to be_success
        expect(WebMock).not_to have_requested(:post, checkout_configurations_url)
      end
    end

    context "when Whop refuses the request" do
      before do
        stub_request(:post, checkout_configurations_url).to_return(status: 403, body: {error: {type: "forbidden"}}.to_json)
      end

      it "returns a third party failure and sends an error webhook" do
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(SendWebhookJob).to have_been_enqueued.with("customer.payment_provider_error", customer, provider_error: hash_including(error_code: "403"))
      end
    end

    context "when the connection's provider is not the customer's payment provider" do
      let(:customer_whop_provider) { create(:whop_provider, organization:, account_id: "biz_Customer12345678") }
      let(:customer) do
        create(:customer, organization:, currency: "USD", payment_provider: "whop", payment_provider_code: customer_whop_provider.code)
      end

      it "creates the setup link in the account of the customer's payment provider" do
        result

        expect(WebMock).to have_requested(:post, checkout_configurations_url).with(body: hash_including(account_id: "biz_Customer12345678"))
      end

      context "with multi_connection" do
        before { organization.enable_feature_flag!(:multi_connection) }

        it "creates the setup link in the account of the connection's provider" do
          result

          expect(WebMock).to have_requested(:post, checkout_configurations_url).with(body: hash_including(account_id: "biz_Lago1234567890"))
        end

        context "when the customer also has a connection to its payment provider", skip: "Needs payment_provider_customers unique on (customer_id, payment_provider_id) instead of (customer_id, type)." do
          before { create(:whop_customer, customer:, payment_provider: customer_whop_provider, is_default: true) }

          it "creates the setup link in the account of the given connection's provider" do
            result

            expect(WebMock).to have_requested(:post, checkout_configurations_url).once
            expect(WebMock).to have_requested(:post, checkout_configurations_url).with(body: hash_including(account_id: "biz_Lago1234567890"))
          end
        end
      end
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

    %w[us_bank_account sepa_debit].each do |bank_debit|
      context "when the buyer saved a #{bank_debit}" do
        let(:payment_instrument) { {"payment_method_type" => bank_debit} }

        it "saves it as the default method to charge" do
          expect(result).to be_success
          expect(result.payment_method).to have_attributes(
            provider_method_id: "payt_New1234567890", provider_method_type: bank_debit, is_default: true
          )
        end
      end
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
