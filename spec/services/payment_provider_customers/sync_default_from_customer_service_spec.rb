# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::SyncDefaultFromCustomerService do
  subject(:result) { described_class.call(customer:) }

  let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
  let(:customer) { create(:customer, organization:, payment_provider:, payment_provider_code:) }
  let(:payment_provider) { "stripe" }
  let(:payment_provider_code) { stripe_provider.code }
  let(:stripe_provider) { create(:stripe_provider, organization:, code: "stripe_us") }
  let(:stripe_connection) { create(:stripe_customer, customer:, payment_provider: stripe_provider, is_default: false) }
  let(:gocardless_connection) { create(:gocardless_customer, customer:, is_default: true) }

  before do
    stripe_connection
    gocardless_connection
  end

  describe "#call" do
    it "sets the connection to the customer's payment provider as default" do
      expect(result).to be_success
      expect(result.payment_provider_customer).to eq(stripe_connection)
      expect(stripe_connection.reload.is_default).to be(true)
      expect(gocardless_connection.reload.is_default).to be(false)
    end

    context "when the connection has no payment provider" do
      let(:stripe_connection) { create(:stripe_customer, customer:, is_default: false) }

      it "sets it as default" do
        expect(result.payment_provider_customer).to eq(stripe_connection)
        expect(stripe_connection.reload.is_default).to be(true)
      end
    end

    context "when the customer's connection of its provider type is to another account" do
      let(:payment_provider_code) { "stripe_eu" }

      before { create(:stripe_provider, organization:, code: "stripe_eu") }

      it "leaves the customer without a default connection" do
        expect(result.payment_provider_customer).to be_nil
        expect(stripe_connection.reload.is_default).to be(false)
        expect(gocardless_connection.reload.is_default).to be(false)
      end
    end

    context "when the customer has no payment provider" do
      let(:payment_provider) { nil }
      let(:payment_provider_code) { nil }

      it "leaves the customer without a default connection" do
        expect(result.payment_provider_customer).to be_nil
        expect(gocardless_connection.reload.is_default).to be(false)
      end

      it "keeps the connections" do
        result

        expect(customer.payment_provider_customers).to contain_exactly(stripe_connection, gocardless_connection)
      end
    end

    context "without multi_connection" do
      let(:organization) { create(:organization) }

      it "does not change the default connection" do
        expect(result.payment_provider_customer).to be_nil
        expect(stripe_connection.reload.is_default).to be(false)
        expect(gocardless_connection.reload.is_default).to be(true)
      end
    end
  end
end
