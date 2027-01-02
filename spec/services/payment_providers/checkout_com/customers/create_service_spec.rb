# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CheckoutCom::Customers::CreateService do
  subject(:create_service) do
    described_class.new(customer:, payment_provider_id: provider.id, params:, async:)
  end

  let(:organization) { create(:organization) }
  let(:provider) { create(:checkout_com_provider, organization:) }
  let(:customer) { create(:customer, organization:, email: "customer@example.com") }
  let(:params) { {sync_with_provider: true} }
  let(:async) { true }

  describe "#call" do
    it "creates the provider customer and enqueues the provider sync" do
      result = create_service.call

      expect(result).to be_success
      expect(result.provider_customer).to be_a(PaymentProviderCustomers::CheckoutComCustomer)
      expect(PaymentProviderCustomers::CheckoutComCreateJob).to have_been_enqueued
    end

    context "when sync is not requested" do
      let(:params) { {} }

      it "does not enqueue the provider sync" do
        expect(create_service.call).to be_success
        expect(PaymentProviderCustomers::CheckoutComCreateJob).not_to have_been_enqueued
      end
    end

    context "when a provider customer id is given" do
      let(:params) { {provider_customer_id: "cus_existing", sync_with_provider: true} }

      it "stores it without enqueueing the provider sync" do
        result = create_service.call

        expect(result.provider_customer.provider_customer_id).to eq("cus_existing")
        expect(PaymentProviderCustomers::CheckoutComCreateJob).not_to have_been_enqueued
      end
    end
  end
end
