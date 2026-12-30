# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::GenerateCheckoutUrlService do
  subject(:generate_checkout_url_service) { described_class.new(customer:) }

  let_it_be(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }

  describe ".call" do
    let(:stripe_provider) { create(:stripe_provider, organization:) }

    context "when payment provider is linked" do
      before do
        create(
          :stripe_customer,
          customer_id: customer.id,
          payment_provider: stripe_provider
        )

        customer.update(payment_provider: "stripe")

        allow(PaymentProviderCustomers::StripeService).to receive(:call)
          .with(:generate_checkout_url, anything, send_webhook: false)
          .and_return(BaseResult[:checkout_url].new.tap { |r| r.checkout_url = "http://foo.bar" })
      end

      it "returns the generated checkout url" do
        result = generate_checkout_url_service.call

        expect(result.checkout_url).to eq("http://foo.bar")
      end
    end

    context "when Adyen raises what the checkout URL job retries on" do
      let(:adyen_provider) { create(:adyen_provider, organization:) }

      before do
        create(:adyen_customer, customer:, payment_provider: adyen_provider)
        customer.update!(payment_provider: "adyen", payment_provider_code: adyen_provider.code)

        allow(PaymentProviderCustomers::AdyenService).to receive(:call)
          .and_raise(Adyen::AuthenticationError.new("Unauthorized", nil))
      end

      it "returns a third-party failure" do
        result = generate_checkout_url_service.call

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(third_party: "Adyen", error_code: 401, error_message: "Unauthorized")
      end
    end

    context "when GoCardless refuses the billing request" do
      let(:gocardless_provider) { create(:gocardless_provider, organization:) }

      before do
        create(:gocardless_customer, customer:, payment_provider: gocardless_provider)
        customer.update!(payment_provider: "gocardless", payment_provider_code: gocardless_provider.code)

        allow(PaymentProviderCustomers::GocardlessService).to receive(:call)
          .and_raise(GoCardlessPro::InvalidApiUsageError.new("message" => "Customer not found", "code" => 422))
      end

      it "returns a third-party failure" do
        result = generate_checkout_url_service.call

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(third_party: "GoCardless", error_code: 422, error_message: "Customer not found")
      end
    end

    context "when Stripe cannot be reached" do
      before do
        create(:stripe_customer, customer:, payment_provider: stripe_provider)
        customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code)

        allow(PaymentProviderCustomers::StripeService).to receive(:call)
          .and_raise(Stripe::APIConnectionError.new("Connection refused"))
      end

      it "returns a third-party failure" do
        result = generate_checkout_url_service.call

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(third_party: "Stripe", error_code: nil, error_message: "Connection refused")
      end
    end

    context "when customer is blank" do
      it "returns an error" do
        result = described_class.call(customer: nil)

        expect(result).not_to be_success
        expect(result.error.message).to eq("customer_not_found")
      end
    end

    context "when payment provider is blank" do
      it "returns an error" do
        result = generate_checkout_url_service.call

        expect(result).not_to be_success
      end
    end

    context "when the provider refuses the checkout" do
      before do
        create(:stripe_customer, customer:, payment_provider: stripe_provider)
        customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code)

        allow(PaymentProviderCustomers::StripeService).to receive(:call)
          .and_return(BaseResult.new.single_validation_failure!(field: :provider_payment_methods, error_code: "no_payment_methods_to_setup_available"))
      end

      it "passes the failure on" do
        result = generate_checkout_url_service.call

        expect(result).not_to be_success
        expect(result.error.messages).to eq(provider_payment_methods: ["no_payment_methods_to_setup_available"])
      end
    end

    context "when a connection is given without multi_connection" do
      subject(:result) { described_class.call(customer:, payment_provider_customer:) }

      let(:payment_provider_customer) do
        create(:gocardless_customer, customer:, payment_provider: create(:gocardless_provider, organization:), is_default: false)
      end
      let(:stripe_customer) { create(:stripe_customer, customer:, payment_provider: stripe_provider, is_default: true) }

      before do
        stripe_customer
        customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code)

        allow(PaymentProviderCustomers::StripeService).to receive(:call)
          .and_return(BaseResult[:checkout_url].new.tap { |r| r.checkout_url = "http://foo.bar" })
      end

      it "ignores it and uses the connection of the customer's payment provider" do
        expect(result.checkout_url).to eq("http://foo.bar")
        expect(result.payment_provider).to be_nil
        expect(PaymentProviderCustomers::StripeService).to have_received(:call)
          .with(:generate_checkout_url, stripe_customer, send_webhook: false)
      end
    end

    context "with multi_connection" do
      subject(:result) { described_class.call(customer:, payment_provider_customer:) }

      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:gocardless_provider) { create(:gocardless_provider, organization:) }
      let(:default_connection) { create(:stripe_customer, customer:, payment_provider: stripe_provider, is_default: true) }
      let(:connection) { create(:gocardless_customer, customer:, payment_provider: gocardless_provider, is_default: false) }
      let(:payment_provider_customer) { nil }

      before do
        default_connection
        connection

        allow(PaymentProviderCustomers::StripeService).to receive(:call)
          .and_return(BaseResult[:checkout_url].new.tap { |r| r.checkout_url = "http://stripe.test" })
        allow(PaymentProviderCustomers::GocardlessService).to receive(:call)
          .and_return(BaseResult[:checkout_url].new.tap { |r| r.checkout_url = "http://gocardless.test" })
      end

      context "when no connection is given" do
        it "generates the checkout url for the default connection" do
          expect(result.checkout_url).to eq("http://stripe.test")
          expect(result.payment_provider).to eq(stripe_provider)
          expect(PaymentProviderCustomers::StripeService).to have_received(:call)
            .with(:generate_checkout_url, default_connection, send_webhook: false)
          expect(PaymentProviderCustomers::GocardlessService).not_to have_received(:call)
        end
      end

      context "when the default connection is not the customer's payment provider" do
        before { customer.update!(payment_provider: "gocardless", payment_provider_code: gocardless_provider.code) }

        it "still generates the checkout url for the default connection" do
          expect(result.payment_provider).to eq(stripe_provider)
          expect(PaymentProviderCustomers::GocardlessService).not_to have_received(:call)
        end
      end

      context "when the customer has no default connection" do
        let(:default_connection) { nil }

        it "returns a validation failure" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(base: ["no_linked_payment_provider"])
        end
      end

      context "when the default connection is manual" do
        let(:default_connection) { create(:manual_payment_provider_customer, customer:, is_default: true) }

        it "returns a validation failure" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(base: ["no_linked_payment_provider"])
        end
      end

      context "when a connection is given" do
        let(:payment_provider_customer) { connection }

        it "generates the checkout url for that connection" do
          expect(result.checkout_url).to eq("http://gocardless.test")
          expect(result.payment_provider).to eq(gocardless_provider)
          expect(PaymentProviderCustomers::GocardlessService).to have_received(:call)
            .with(:generate_checkout_url, connection, send_webhook: false)
          expect(PaymentProviderCustomers::StripeService).not_to have_received(:call)
        end
      end

      context "when the given connection is manual" do
        let(:payment_provider_customer) { create(:manual_payment_provider_customer, customer:, is_default: false) }

        it "returns a validation failure" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(base: ["no_linked_payment_provider"])
          expect(PaymentProviderCustomers::StripeService).not_to have_received(:call)
        end
      end

      context "when the given connection belongs to another customer" do
        let(:payment_provider_customer) do
          create(:stripe_customer, customer: create(:customer, organization:), payment_provider: stripe_provider)
        end

        it "returns a not found failure" do
          expect(result).not_to be_success
          expect(result.error.error_code).to eq("payment_provider_customer_not_found")
          expect(PaymentProviderCustomers::StripeService).not_to have_received(:call)
        end
      end
    end
  end
end
