# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::BasePayload do
  subject(:payload) { described_class.new(integration:, billing_entity:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { create(:billing_entity, organization:) }
  let(:integration) { create(:anrok_integration, organization:) }
  let(:product) { create(:product, organization:) }
  let(:fee) { instance_double(Fee, invoiceable_id: product.id) }

  describe "Product mapping lookup" do
    it "returns the Billing Entity Product mapping" do
      create(:anrok_mapping, integration:, organization:, mappable: product)
      product_mapping = create(:anrok_mapping, integration:, organization:, billing_entity:, mappable: product)

      expect(payload.product_item(fee)).to eq(product_mapping)
    end

    it "returns the organization Product mapping when no Billing Entity mapping exists" do
      product_mapping = create(:anrok_mapping, integration:, organization:, mappable: product)

      expect(payload.product_item(fee)).to eq(product_mapping)
    end

    it "returns the Billing Entity fallback when the Product has no mapping" do
      create(:anrok_collection_mapping, integration:, organization:, mapping_type: :fallback_item)
      fallback_mapping = create(
        :anrok_collection_mapping,
        integration:,
        organization:,
        billing_entity:,
        mapping_type: :fallback_item
      )

      expect(payload.product_item(fee)).to eq(fallback_mapping)
    end

    it "returns the organization fallback when no Product or Billing Entity mapping exists" do
      fallback_mapping = create(
        :anrok_collection_mapping,
        integration:,
        organization:,
        mapping_type: :fallback_item
      )

      expect(payload.product_item(fee)).to eq(fallback_mapping)
    end
  end

  describe "#with_tax_type" do
    subject(:line) { payload.send(:with_tax_type, {"item_code" => "item-1"}) }

    let(:integration) { create(:xero_integration, organization:) }

    def create_tax_mapping(settings:, billing_entity: nil)
      create(:xero_collection_mapping, integration:, organization:, billing_entity:, mapping_type: :tax, settings:)
    end

    it "sets the tax type of the tax mapping on the line" do
      create_tax_mapping(settings: {tax_type: "OUTPUT2"})

      expect(line).to eq("item_code" => "item-1", "tax_type" => "OUTPUT2")
    end

    it "sets the Billing Entity tax type over the organization one" do
      create_tax_mapping(settings: {tax_type: "INPUT2"})
      create_tax_mapping(settings: {tax_type: "OUTPUT2"}, billing_entity:)

      expect(line).to eq("item_code" => "item-1", "tax_type" => "OUTPUT2")
    end

    it "sets the organization tax type when no Billing Entity mapping exists" do
      create_tax_mapping(settings: {tax_type: "INPUT2"})

      expect(line).to eq("item_code" => "item-1", "tax_type" => "INPUT2")
    end

    it "omits the key when the tax mapping has no tax type" do
      create_tax_mapping(settings: {external_id: "xero-123"})

      expect(line).to eq("item_code" => "item-1")
    end

    it "omits the key when the tax type is blank" do
      create_tax_mapping(settings: {tax_type: ""})

      expect(line).to eq("item_code" => "item-1")
    end

    it "omits the key without a tax mapping" do
      create(:xero_collection_mapping, integration:, organization:, mapping_type: :account)

      expect(line).to eq("item_code" => "item-1")
    end
  end
end
