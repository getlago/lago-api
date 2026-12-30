# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CreateCustomerFactory do
  subject(:new_instance) { described_class.new_instance(provider:, customer:, payment_provider_id:, params:, async:) }

  before_all do
    create_default(:organization)
  end

  let_it_be(:customer) { create(:customer) }
  let(:payment_provider_id) { create(:stripe_provider, organization: customer.organization).id }
  let(:params) { {provider_customer_id: "id", sync_with_provider: true} }
  let(:async) { true }

  let(:provider) { "stripe" }

  describe ".new_instance" do
    it "creates an instance of the stripe service" do
      expect(new_instance).to be_instance_of(PaymentProviders::Stripe::Customers::CreateService)
    end

    context "when provider is adyen" do
      let(:provider) { "adyen" }
      let(:payment_provider_id) { create(:adyen_provider, organization: customer.organization).id }

      it "creates an instance of the adyen service" do
        expect(new_instance).to be_instance_of(PaymentProviders::Adyen::Customers::CreateService)
      end
    end

    context "when provider is cashfree" do
      let(:provider) { "cashfree" }
      let(:payment_provider_id) { create(:cashfree_provider, organization: customer.organization).id }

      it "creates an instance of the cashfree service" do
        expect(new_instance).to be_instance_of(PaymentProviders::Cashfree::Customers::CreateService)
      end
    end

    context "when provider is gocardless" do
      let(:provider) { "gocardless" }
      let(:payment_provider_id) { create(:gocardless_provider, organization: customer.organization).id }

      it "creates an instance of the gocardless service" do
        expect(new_instance).to be_instance_of(PaymentProviders::Gocardless::Customers::CreateService)
      end
    end

    context "when provider is flutterwave" do
      let(:provider) { "flutterwave" }
      let(:payment_provider_id) { create(:flutterwave_provider, organization: customer.organization).id }

      it "creates an instance of the flutterwave service" do
        expect(new_instance).to be_instance_of(PaymentProviders::Flutterwave::Customers::CreateService)
      end
    end

    context "when provider is whop" do
      let(:provider) { "whop" }
      let(:payment_provider_id) { create(:whop_provider, organization: customer.organization).id }

      it "creates an instance of the whop service" do
        expect(new_instance).to be_instance_of(PaymentProviders::Whop::Customers::CreateService)
      end
    end
  end
end
