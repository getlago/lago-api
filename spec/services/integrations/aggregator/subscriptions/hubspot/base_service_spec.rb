# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Subscriptions::Hubspot::BaseService do
  let(:service) { described_class.new(subscription:) }
  let(:integration) { create(:hubspot_integration, organization:) }
  let(:integration_customer) { create(:hubspot_customer, integration:, customer:) }
  let(:subscription) { create(:subscription, customer:, plan:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:plan) { create(:plan, organization:) }
  let_it_be(:customer, refind: true) { create(:customer, organization:) }

  describe "#initialize" do
    it "assigns the subscription" do
      expect(service.instance_variable_get(:@subscription)).to eq(subscription)
    end
  end

  describe "#integration_customer" do
    before do
      integration_customer
      create(:netsuite_customer, customer:)
    end

    it "returns the first hubspot kind integration customer" do
      expect(service.send(:integration_customer)).to eq(integration_customer)
    end

    it "memoizes the integration customer" do
      service.send(:integration_customer)
      expect(service.instance_variable_get(:@integration_customer)).to eq(integration_customer)
    end

    context "when the subscription skips the CRM connection" do
      before { create(:billing_object_connection, owner: subscription, category: :crm, behavior: :skip) }

      it "returns the customer's hubspot connection" do
        expect(service.send(:integration_customer)).to eq(integration_customer)
      end
    end

    context "with multi_connection enabled" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:customer) { create(:customer, organization:) }
      let(:plan) { create(:plan, organization:) }

      it "returns the customer's default hubspot connection" do
        expect(service.send(:integration_customer)).to eq(integration_customer)
      end

      context "when the subscription skips the CRM connection" do
        before { create(:billing_object_connection, owner: subscription, category: :crm, behavior: :skip) }

        it "returns nil" do
          expect(service.send(:integration_customer)).to be_nil
        end
      end
    end
  end
end
