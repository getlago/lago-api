# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::IntegrationMappings::Create do
  let(:required_permission) { "organization:integrations:update" }
  let(:external_account_code) { Faker::Barcode.ean }
  let(:external_id) { SecureRandom.uuid }
  let(:external_name) { Faker::Commerce.department }
  let(:mutation) do
    <<-GQL
      mutation($input: CreateIntegrationMappingInput!) {
        createIntegrationMapping(input: $input) {
          id,
          integrationId,
          mappableId,
          mappableType,
          billingEntityId,
          externalAccountCode,
          externalId,
          externalName
        }
      }
    GQL
  end
  let(:input) do
    {
      integrationId: integration.id,
      mappableId: mappable.id,
      mappableType: "AddOn",
      externalAccountCode: external_account_code,
      externalId: external_id,
      externalName: external_name,
      **(billing_entity_id ? {billingEntityId: billing_entity_id} : {})
    }
  end
  let(:billing_entity_id) { nil }
  let(:integration) { create(:netsuite_integration, organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:mappable) { create_default(:add_on, organization:) }
  let_it_be(:membership) { create_default(:membership) }

  def create_integration_mapping(input:, raw: false)
    result = execute_query(query: mutation, input:)
    raw ? result : result["data"]["createIntegrationMapping"]
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "creates an integration mapping" do
    result = create_integration_mapping(input:)

    expect(result).to match(
      "id" => be_present,
      "integrationId" => integration.id,
      "mappableId" => mappable.id,
      "mappableType" => "AddOn",
      "billingEntityId" => nil,
      "externalAccountCode" => external_account_code,
      "externalId" => external_id,
      "externalName" => external_name
    )
  end

  context "with a Product" do
    let(:integration) { create(:anrok_integration, organization:) }
    let(:mappable) { create(:product, organization:) }
    let(:input) { super().merge(mappableType: "Product") }

    it "creates a Product integration mapping" do
      result = create_integration_mapping(input:)

      expect(result).to include(
        "integrationId" => integration.id,
        "mappableId" => mappable.id,
        "mappableType" => "Product"
      )
    end

    context "when the Product belongs to another organization" do
      let(:other_organization) { create(:organization) }
      let(:mappable) { create(:product, organization: other_organization) }

      it "returns an error" do
        result = create_integration_mapping(input:, raw: true)

        expect_graphql_error(result:, message: "Resource not found")
      end
    end
  end

  context "with a QuickBooks integration" do
    let(:integration) { create(:quickbooks_integration, organization:) }

    it "creates a QuickBooks integration mapping" do
      result = create_integration_mapping(input:)

      expect(result).to include(
        "integrationId" => integration.id,
        "mappableId" => mappable.id,
        "mappableType" => "AddOn",
        "billingEntityId" => nil,
        "externalAccountCode" => external_account_code,
        "externalId" => external_id,
        "externalName" => external_name
      )
      expect(IntegrationMappings::QuickbooksMapping.find(result["id"])).to have_attributes(
        external_account_code:,
        external_id:,
        external_name:
      )
    end
  end

  context "with a Fonoa integration" do
    let(:integration) { create(:fonoa_integration, organization:) }
    let(:tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "fs_0504020000") }
    let(:external_id) { tax_code.external_id }

    it "creates a mapping on a tax code of the integration" do
      result = create_integration_mapping(input:)

      expect(result).to include("integrationId" => integration.id, "externalId" => "fs_0504020000")
      expect(IntegrationMappings::FonoaMapping.find(result["id"]).external_id).to eq("fs_0504020000")
    end

    context "when the code is not a tax code of the integration" do
      let(:external_id) { create(:integration_item, integration: create(:fonoa_integration, organization:, code: "fonoa_other"), item_type: :tax).external_id }

      it "answers value_is_invalid on externalId" do
        result = create_integration_mapping(input:, raw: true)

        expect_unprocessable_entity(result, details: {externalId: ["value_is_invalid"]})
        expect(integration.integration_mappings).to be_empty
      end
    end
  end

  context "when the integration belongs to another organization" do
    let(:other_organization) { create(:organization) }
    let(:integration) { create(:netsuite_integration, organization: other_organization) }

    it "returns an error" do
      result = create_integration_mapping(input:, raw: true)

      expect_graphql_error(result:, message: "Resource not found")
    end
  end

  context "with billing entity" do
    let(:billing_entity) { create(:billing_entity, organization: organization) }
    let(:billing_entity_id) { billing_entity.id }

    it "creates an integration mapping with billing entity" do
      result = create_integration_mapping(input:)

      expect(result).to match(
        "id" => be_present,
        "integrationId" => integration.id,
        "mappableId" => mappable.id,
        "mappableType" => "AddOn",
        "billingEntityId" => billing_entity.id,
        "externalAccountCode" => external_account_code,
        "externalId" => external_id,
        "externalName" => external_name
      )
    end

    context "when billing entity belongs to different organization" do
      let(:billing_entity) { create(:billing_entity, organization: create(:organization)) }

      it "returns an error when billing entity belongs to different organization" do
        result = create_integration_mapping(input:, raw: true)

        expect_graphql_error(result:, message: "Resource not found")
      end
    end
  end
end
