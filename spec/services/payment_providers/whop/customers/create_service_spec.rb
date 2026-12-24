# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Customers::CreateService do
  subject(:result) { described_class.call(customer:, payment_provider_id: whop_provider.id, params:, async: true) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:whop_provider) { create(:whop_provider, organization:) }

  context "when the customer is synced with Whop" do
    let(:params) { {sync_with_provider: true} }

    it "creates the provider customer and enqueues the setup link" do
      expect(result).to be_success
      expect(result.provider_customer).to be_a(PaymentProviderCustomers::WhopCustomer)
      expect(result.provider_customer.provider_customer_id).to be_nil
      expect(PaymentProviderCustomers::WhopCreateJob).to have_been_enqueued.with(result.provider_customer)
    end

    context "when the customer was already synced and is updated" do
      before { create(:whop_customer, customer:, payment_provider: whop_provider, provider_customer_id: nil, settings: {sync_with_provider: true}) }

      it "sends no new setup link" do
        expect(result).to be_success
        expect(PaymentProviderCustomers::WhopCreateJob).not_to have_been_enqueued
      end
    end
  end

  context "when an existing Whop member is given" do
    let(:params) { {provider_customer_id: "mber_Lago1234567890"} }

    it "enqueues the lookup of its payment method" do
      expect(result.provider_customer.provider_customer_id).to eq("mber_Lago1234567890")
      expect(PaymentProviderCustomers::WhopCreateJob).to have_been_enqueued.with(result.provider_customer)
    end

    context "when it replaces another member" do
      let!(:whop_customer) { create(:whop_customer, customer:, payment_provider: whop_provider, provider_customer_id: "mber_Old1234567890") }
      let!(:old_method) { create(:payment_method, customer:, payment_provider_customer: whop_customer) }

      it "discards the old member's methods and the setup link still out" do
        whop_customer.update!(setup_checkout_configuration_id: "ch_Old1234567890")

        expect(result).to be_success
        expect(old_method.reload).to be_discarded
        expect(whop_customer.reload.setup_checkout_configuration_id).to be_nil
        expect(PaymentProviderCustomers::WhopCreateJob).to have_been_enqueued.with(whop_customer)
      end
    end

    context "when the customer only has a connection to another Whop provider", skip: "Needs payment_provider_customers unique on (customer_id, payment_provider_id) instead of (customer_id, type)." do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:customer) { create(:customer, organization:) }
      let(:other_provider) { create(:whop_provider, organization:) }
      let(:other_connection) { create(:whop_customer, customer:, payment_provider: other_provider, provider_customer_id: "mber_Old1234567890") }

      before { other_connection }

      it "does not update it" do
        result

        expect(other_connection.reload.provider_customer_id).to eq("mber_Old1234567890")
      end
    end
  end

  context "when nothing asks for a connection" do
    let(:params) { {} }

    it "does not call Whop" do
      expect(result).to be_success
      expect(PaymentProviderCustomers::WhopCreateJob).not_to have_been_enqueued
    end
  end
end
