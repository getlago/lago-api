# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::EnsureDefaultService do
  subject(:result) { described_class.call(payment_provider_customer:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  let(:payment_provider_customer) { create(:stripe_customer, customer:, organization:, is_default: false) }

  describe "#call" do
    it "makes the connection the customer's default" do
      expect(result).to be_success
      expect(result.payment_provider_customer).to eq(payment_provider_customer)
      expect(payment_provider_customer.reload.is_default).to be(true)
    end

    context "when the customer only has other connections that are not the default" do
      before { create(:gocardless_customer, customer:, organization:, is_default: false) }

      it "makes the connection the customer's default" do
        expect(result).to be_success
        expect(payment_provider_customer.reload.is_default).to be(true)
      end
    end

    context "when the customer already has a default connection" do
      let(:gocardless_customer) { create(:gocardless_customer, customer:, organization:, is_default: true) }

      before { gocardless_customer }

      it "keeps the existing default" do
        expect(result).to be_success
        expect(payment_provider_customer.reload.is_default).to be(false)
        expect(gocardless_customer.reload.is_default).to be(true)
      end
    end

    context "when the existing default is discarded" do
      before { create(:gocardless_customer, customer:, organization:, is_default: true).discard! }

      it "makes the connection the customer's default" do
        expect(result).to be_success
        expect(payment_provider_customer.reload.is_default).to be(true)
      end
    end

    context "without a connection" do
      let(:payment_provider_customer) { nil }

      it "returns a successful result" do
        expect(result).to be_success
        expect(result.payment_provider_customer).to be_nil
      end
    end
  end
end
