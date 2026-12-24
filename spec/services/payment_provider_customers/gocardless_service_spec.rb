# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::GocardlessService do
  let(:customer) { create(:customer, organization:) }
  let(:gocardless_provider) { create(:gocardless_provider) }
  let(:organization) { gocardless_provider.organization }
  let(:gocardless_client) { instance_double(GoCardlessPro::Client) }
  let(:gocardless_customers_service) { instance_double(GoCardlessPro::Services::CustomersService) }
  let(:gocardless_billing_request_service) { instance_double(GoCardlessPro::Services::BillingRequestsService) }
  let(:gocardless_billing_request_flow_service) { instance_double(GoCardlessPro::Services::BillingRequestFlowsService) }

  let(:gocardless_customer) do
    create(:gocardless_customer, customer:, provider_customer_id: nil)
  end

  describe ".call(:create)" do
    before do
      allow(GoCardlessPro::Client).to receive(:new)
        .and_return(gocardless_client)
      allow(gocardless_client).to receive(:customers)
        .and_return(gocardless_customers_service)
      allow(gocardless_customers_service).to receive(:create)
        .and_return(GoCardlessPro::Resources::Customer.new("id" => "123"))
    end

    context "when all customer details are present" do
      it "creates a customer with company_name, given_name, and family_name" do
        described_class.call(:create, gocardless_customer)
        expect(gocardless_customers_service).to have_received(:create).with(
          hash_including(
            params: {
              email: customer.email,
              company_name: customer.name,
              given_name: customer.firstname,
              family_name: customer.lastname
            }
          )
        )
      end
    end

    it "creates the gocardless customer" do
      result = described_class.call(:create, gocardless_customer)

      expect(gocardless_customers_service).to have_received(:create)
      expect(result.gocardless_customer.provider_customer_id).to eq("123")
    end

    it "delivers a success webhook" do
      described_class.call(:create, gocardless_customer)

      expect(gocardless_customers_service).to have_received(:create)
      expect(SendWebhookJob).to have_been_enqueued
        .with("customer.payment_provider_created", customer)
    end

    it "triggers checkout job" do
      described_class.call(:create, gocardless_customer)

      expect(gocardless_customers_service).to have_received(:create)
      expect(PaymentProviderCustomers::GocardlessCheckoutUrlJob).to have_been_enqueued
        .with(gocardless_customer)
    end

    context "when customer already have a gocardless customer id" do
      let(:gocardless_customer) do
        create(:gocardless_customer, customer:, provider_customer_id: "cus_123456")
      end

      it "does not call gocardless API" do
        described_class.call(:create, gocardless_customer)

        expect(gocardless_customers_service).not_to have_received(:create)
      end
    end

    context "when failing to create the customer" do
      it "delivers an error webhook" do
        allow(GoCardlessPro::Client).to receive(:new)
          .and_raise(GoCardlessPro::ApiError.new({"message" => "error"}))

        expect { described_class.call(:create, gocardless_customer) }
          .to raise_error(GoCardlessPro::ApiError)

        expect(SendWebhookJob).to have_been_enqueued
          .with(
            "customer.payment_provider_error",
            customer,
            provider_error: {
              message: "error",
              error_code: nil
            }
          )
      end
    end
  end

  describe ".call(:update)" do
    it "returns result" do
      expect(described_class.call(:update, gocardless_customer)).to be_a(BaseResult)
    end
  end

  describe ".call(:generate_checkout_url)" do
    before do
      allow(GoCardlessPro::Client).to receive(:new)
        .and_return(gocardless_client)
      allow(gocardless_client).to receive(:billing_requests)
        .and_return(gocardless_billing_request_service)
      allow(gocardless_billing_request_service).to receive(:create)
        .and_return(GoCardlessPro::Resources::BillingRequest.new("id" => "123"))

      allow(gocardless_client).to receive(:billing_request_flows)
        .and_return(gocardless_billing_request_flow_service)
      allow(gocardless_billing_request_flow_service).to receive(:create)
        .and_return(GoCardlessPro::Resources::BillingRequestFlow.new("authorisation_url" => "https://example.com"))
    end

    it "receives billing request flow response" do
      described_class.call(:generate_checkout_url, gocardless_customer)

      expect(gocardless_billing_request_service).to have_received(:create)
      expect(gocardless_billing_request_flow_service).to have_received(:create)
    end

    it "delivers a webhook with checkout url" do
      described_class.call(:generate_checkout_url, gocardless_customer)

      expect(gocardless_billing_request_service).to have_received(:create)
      expect(gocardless_billing_request_flow_service).to have_received(:create)
      expect(SendWebhookJob).to have_been_enqueued
        .with("customer.checkout_url_generated", customer, checkout_url: "https://example.com")
    end
  end

  describe "#success_redirect_url" do
    subject(:success_redirect_url) do
      service = described_class.new
      service.instance_variable_set(:@gocardless_customer, gocardless_customer)
      service.__send__(:success_redirect_url)
    end

    context "when payment provider has success redirect url" do
      it "returns payment provider's success redirect url" do
        expect(success_redirect_url).to eq(gocardless_provider.success_redirect_url)
      end
    end

    context "when payment provider has no success redirect url" do
      let(:gocardless_provider) { create(:gocardless_provider, success_redirect_url: nil) }

      it "returns the default success redirect url" do
        expect(success_redirect_url).to eq(PaymentProviders::GocardlessProvider::SUCCESS_REDIRECT_URL)
      end
    end

    context "when the connection's provider is not the customer's payment provider" do
      let(:customer_gocardless_provider) { create(:gocardless_provider, organization:, success_redirect_url: "https://example.com/customer") }
      let(:customer) do
        create(:customer, organization:, payment_provider: "gocardless", payment_provider_code: customer_gocardless_provider.code)
      end
      let(:gocardless_customer) { create(:gocardless_customer, customer:, payment_provider: gocardless_provider) }

      it "returns the success redirect url of the customer's payment provider" do
        expect(success_redirect_url).to eq("https://example.com/customer")
      end

      context "with multi_connection" do
        before { organization.enable_feature_flag!(:multi_connection) }

        it "returns the success redirect url of the connection's provider" do
          expect(success_redirect_url).to eq(gocardless_provider.success_redirect_url)
        end

        context "when the customer also has a connection to its payment provider", skip: "Needs payment_provider_customers unique on (customer_id, payment_provider_id) instead of (customer_id, type)." do
          before { create(:gocardless_customer, customer:, payment_provider: customer_gocardless_provider, is_default: true) }

          it "returns the success redirect url of the given connection's provider" do
            expect(success_redirect_url).to eq(gocardless_provider.success_redirect_url)
          end
        end
      end
    end
  end
end
