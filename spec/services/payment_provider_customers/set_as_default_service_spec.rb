# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::SetAsDefaultService do
  subject(:set_as_default_service) { described_class.new(payment_provider_customer:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  let(:stripe_customer) { create(:stripe_customer, customer:, organization:, code: "stripe_eu", is_default: true) }
  let(:gocardless_customer) { create(:gocardless_customer, customer:, organization:, code: "gocardless_eu", is_default: false) }

  let(:payment_provider_customer) { gocardless_customer }

  before do
    stripe_customer
    gocardless_customer
  end

  describe "#call" do
    it "sets the target as default and clears the customer's other payment connections" do
      result = set_as_default_service.call

      expect(result).to be_success
      expect(gocardless_customer.reload.is_default).to be(true)
      expect(stripe_customer.reload.is_default).to be(false)
    end

    it "does not change the customer's payment provider" do
      expect { set_as_default_service.call }.not_to change { customer.reload.attributes.slice("payment_provider", "payment_provider_code") }
    end

    context "with multi_connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_eu") }
      let(:gocardless_provider) { create(:gocardless_provider, organization:, code: "gocardless_eu") }
      let(:gocardless_customer) do
        create(:gocardless_customer, customer:, organization:, payment_provider: gocardless_provider, code: "gocardless_eu", is_default: false)
      end

      it "sets the customer's payment provider to the connection's" do
        set_as_default_service.call

        expect(customer.reload).to have_attributes(payment_provider: "gocardless", payment_provider_code: "gocardless_eu")
      end

      context "when the connection is the manual one" do
        let(:payment_provider_customer) { create(:manual_payment_provider_customer, customer:, organization:) }

        it "clears the customer's payment provider" do
          set_as_default_service.call

          expect(customer.reload).to have_attributes(payment_provider: nil, payment_provider_code: nil)
        end
      end

      context "when the connection has no payment provider" do
        let(:gocardless_customer) do
          create(:gocardless_customer, customer:, organization:, code: "gocardless_eu", is_default: false)
        end

        it "does not change the customer's payment provider" do
          expect { set_as_default_service.call }.not_to change { customer.reload.attributes.slice("payment_provider", "payment_provider_code") }
        end
      end
    end

    context "when the connection is already default" do
      let(:payment_provider_customer) { stripe_customer }

      it "is a no-op and returns the record" do
        result = set_as_default_service.call

        expect(result).to be_success
        expect(result.payment_provider_customer).to eq(stripe_customer)
        expect(gocardless_customer.reload.is_default).to be(false)
      end
    end

    context "when the payment_provider_customer is nil" do
      let(:payment_provider_customer) { nil }

      it "returns a not found failure" do
        result = set_as_default_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
      end
    end
  end
end
