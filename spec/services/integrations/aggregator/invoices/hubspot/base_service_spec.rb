# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Invoices::Hubspot::BaseService do
  let(:service) { described_class.new(invoice:) }
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:integration) { create(:hubspot_integration, organization:) }
  let(:integration_customer) { create(:hubspot_customer, integration:, customer:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  describe "#initialize" do
    it "assigns the invoice" do
      expect(service.instance_variable_get(:@invoice)).to eq(invoice)
    end
  end

  describe "#integration_customer" do
    before do
      integration_customer
      create(:netsuite_customer, customer:)
    end

    it "returns the first Hubspot kind integration customer" do
      expect(service.send(:integration_customer)).to eq(integration_customer)
    end

    it "memoizes the integration customer" do
      service.send(:integration_customer)
      expect(service.instance_variable_get(:@integration_customer)).to eq(integration_customer)
    end

    context "when the invoice skipped the CRM connection" do
      before do
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: nil)
      end

      it "returns the customer's Hubspot connection" do
        expect(service.send(:integration_customer)).to eq(integration_customer)
      end
    end

    context "with multi_connection enabled" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:customer) { create(:customer, organization:) }

      it "returns the customer's default Hubspot connection" do
        expect(service.send(:integration_customer)).to eq(integration_customer)
      end

      context "when the invoice skipped the CRM connection" do
        before do
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: nil)
        end

        it "returns nil" do
          expect(service.send(:integration_customer)).to be_nil
        end
      end

      context "when the invoice snapshotted the Hubspot connection" do
        before do
          create(:salesforce_customer, customer:, is_default: false)
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer:)
        end

        it "returns the snapshotted connection" do
          expect(service.send(:integration_customer)).to eq(integration_customer)
        end
      end
    end
  end
end
