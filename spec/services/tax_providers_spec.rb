# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxProviders do
  let(:organization) { create(:organization) }

  describe ".for" do
    subject(:adapter) { described_class.for(integration) }

    context "with a Fonoa integration" do
      let(:integration) { build(:fonoa_integration, organization:) }

      it "returns the Fonoa adapter" do
        expect(adapter).to be_a(TaxProviders::FonoaAdapter)
      end
    end

    context "with an Anrok integration" do
      let(:integration) { build(:anrok_integration, organization:) }

      it "returns the Nango adapter" do
        expect(adapter).to be_a(TaxProviders::NangoAdapter)
      end
    end

    context "with an Avalara integration" do
      let(:integration) { build(:avalara_integration, organization:) }

      it "returns the Nango adapter" do
        expect(adapter).to be_a(TaxProviders::NangoAdapter)
      end
    end

    context "without an integration" do
      let(:integration) { nil }

      it "returns the Nango adapter" do
        expect(adapter).to be_a(TaxProviders::NangoAdapter)
      end
    end
  end

  describe ".for_customer" do
    subject(:adapter) { described_class.for_customer(customer) }

    let(:customer) { create(:customer, organization:) }

    context "with a saved customer linked to Anrok" do
      before { create(:anrok_customer, customer:) }

      it "returns the Nango adapter" do
        expect(adapter).to be_a(TaxProviders::NangoAdapter)
      end
    end

    context "with a customer linked to Fonoa after a non tax integration" do
      before do
        create(:netsuite_customer, customer:)
        create(:fonoa_customer, customer:)
      end

      it "returns the adapter of the tax link" do
        expect(adapter).to be_a(TaxProviders::FonoaAdapter)
      end
    end

    context "with an unsaved customer whose Fonoa link is only built in memory" do
      let(:customer) { build(:customer, organization:) }

      before do
        customer.integration_customers.build(
          type: "IntegrationCustomers::FonoaCustomer",
          integration: create(:fonoa_integration, organization:),
          organization:
        )
      end

      it "reads the link in memory" do
        expect(adapter).to be_a(TaxProviders::FonoaAdapter)
      end
    end

    context "with an unsaved customer whose Anrok link is only built in memory" do
      let(:customer) { build(:customer, organization:) }

      before do
        customer.integration_customers.build(
          type: "IntegrationCustomers::AnrokCustomer",
          integration: create(:anrok_integration, organization:),
          organization:
        )
      end

      it "returns the Nango adapter" do
        expect(adapter).to be_a(TaxProviders::NangoAdapter)
      end
    end

    context "with a customer without a tax link" do
      it "returns the Nango adapter" do
        expect(adapter).to be_a(TaxProviders::NangoAdapter)
      end
    end
  end
end
