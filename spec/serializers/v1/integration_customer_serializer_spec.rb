# frozen_string_literal: true

require "rails_helper"

RSpec.describe ::V1::IntegrationCustomerSerializer do
  subject(:serializer) { described_class.new(integration_customer, root_name: "integration_customer") }

  let(:integration_customer) { create(:netsuite_customer) }

  it "serializes the object" do
    result = JSON.parse(serializer.to_json)

    expect(result["integration_customer"]).to include(
      "lago_id" => integration_customer.id,
      "external_customer_id" => integration_customer.external_customer_id,
      "type" => "netsuite",
      "code" => integration_customer.code,
      "is_default" => integration_customer.is_default,
      "category" => integration_customer.category,
      "sync_with_provider" => integration_customer.sync_with_provider,
      "subsidiary_id" => integration_customer.subsidiary_id
    )
  end

  context "with a Fonoa customer" do
    let(:integration_customer) do
      create(:fonoa_customer, settings: {sync_with_provider: true, lookup_status: "valid", lookup_validation_id: "lv_1"})
    end

    it "serializes it without the tax ID check results" do
      result = JSON.parse(serializer.to_json)

      expect(result["integration_customer"]).to eq(
        "lago_id" => integration_customer.id,
        "external_customer_id" => integration_customer.external_customer_id,
        "type" => "fonoa",
        "integration_code" => integration_customer.integration.code,
        "code" => integration_customer.code,
        "is_default" => integration_customer.is_default,
        "category" => integration_customer.category,
        "sync_with_provider" => true
      )
    end
  end

  describe "#type" do
    subject(:type_call) { serializer.__send__(:type) }

    let(:integration_customer) { create(:netsuite_customer) }

    context "when customer is a netsuite customer" do
      it "returns netsuite" do
        expect(subject).to eq("netsuite")
      end
    end

    context "when customer is an anrok customer" do
      let(:integration_customer) { create(:anrok_customer) }

      it "returns anrok" do
        expect(subject).to eq("anrok")
      end
    end

    context "when customer is an avalara customer" do
      let(:integration_customer) { create(:avalara_customer) }

      it "returns avalara" do
        expect(subject).to eq("avalara")
      end
    end

    context "when customer is a xero customer" do
      let(:integration_customer) { create(:xero_customer) }

      it "returns xero" do
        expect(subject).to eq("xero")
      end
    end

    context "when customer is a quickbooks customer" do
      let(:integration_customer) { create(:quickbooks_customer) }

      it "returns quickbooks" do
        expect(subject).to eq("quickbooks")
      end
    end

    context "when customer is a hubspot customer" do
      let(:integration_customer) { create(:hubspot_customer) }

      it "returns hubspot" do
        expect(subject).to eq("hubspot")
      end
    end

    context "when customer is a salesforce customer" do
      let(:integration_customer) { create(:salesforce_customer) }

      it "returns salesforce" do
        expect(subject).to eq("salesforce")
      end
    end
  end
end
