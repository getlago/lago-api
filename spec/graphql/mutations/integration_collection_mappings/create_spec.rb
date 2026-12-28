# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::IntegrationCollectionMappings::Create do
  subject { execute_query(query:, input:) }

  let(:required_permission) { "organization:integrations:update" }
  let(:external_account_code) { Faker::Barcode.ean }
  let(:external_id) { SecureRandom.uuid }
  let(:external_name) { Faker::Commerce.department }
  let(:query) do
    <<-GQL
      mutation($input: CreateIntegrationCollectionMappingInput!) {
        createIntegrationCollectionMapping(input: $input) {
          id,
          integrationId,
          mappingType,
          externalAccountCode,
          externalId,
          externalName,
          currencies {currencyCode currencyExternalCode}
        }
      }
    GQL
  end
  let(:input) do
    {
      integrationId: integration.id,
      mappingType: mapping_type,
      externalAccountCode: external_account_code,
      externalId: external_id,
      externalName: external_name,
      **(billing_entity_id ? {billingEntityId: billing_entity_id} : {})
    }
  end
  let(:billing_entity_id) { nil }
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:mapping_type) { %i[fallback_item coupon subscription_fee minimum_commitment tax prepaid_credit].sample.to_s }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }

  def create_integration_collection_mapping(input:, raw: false)
    result = execute_query(query:, input:)
    raw ? result : result["data"]["createIntegrationCollectionMapping"]
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "creates an integration collection mapping" do
    result = create_integration_collection_mapping(input:)

    expect(result).to match(
      "id" => be_present,
      "integrationId" => integration.id,
      "mappingType" => mapping_type,
      "externalAccountCode" => external_account_code,
      "externalId" => external_id,
      "externalName" => external_name,
      "currencies" => nil
    )
  end

  context "when the integration belongs to another organization" do
    let(:other_organization) { create(:organization) }
    let(:integration) { create(:netsuite_integration, organization: other_organization) }

    it "returns an error" do
      result = create_integration_collection_mapping(input:, raw: true)

      expect_graphql_error(result:, message: "Resource not found")
    end
  end

  context "with a QuickBooks integration" do
    let(:integration) { create(:quickbooks_integration, organization:) }
    let(:mapping_type) { "fallback_item" }
    let(:query) do
      <<-GQL
        mutation($input: CreateIntegrationCollectionMappingInput!) {
          createIntegrationCollectionMapping(input: $input) {
            id,
            integrationId,
            mappingType,
            externalAccountCode,
            externalId,
            externalName
          }
        }
      GQL
    end

    it "creates a QuickBooks integration collection mapping" do
      result = create_integration_collection_mapping(input:)

      expect(result).to include(
        "integrationId" => integration.id,
        "mappingType" => "fallback_item",
        "externalAccountCode" => external_account_code,
        "externalId" => external_id,
        "externalName" => external_name
      )
      expect(integration.integration_collection_mappings.sole)
        .to be_a(IntegrationCollectionMappings::QuickbooksCollectionMapping)
        .and have_attributes(id: result["id"])
    end

    context "with a tax mapping" do
      let(:mapping_type) { "tax" }
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate:) }
      let(:tax_rate) { "0" }
      let(:external_id) { tax_code.external_id }

      it "creates the mapping on a 0% tax code" do
        result = create_integration_collection_mapping(input:)

        expect(result).to include("mappingType" => "tax", "externalId" => tax_code.external_id)
      end

      context "when the tax code has a non-zero rate" do
        let(:tax_rate) { "8.0" }

        it "returns a validation error" do
          result = create_integration_collection_mapping(input:, raw: true)

          expect_unprocessable_entity(result, details: {externalId: ["tax_rate_must_be_zero"]})
          expect(integration.integration_collection_mappings).to be_empty
        end
      end

      context "when the id is not a stored tax code" do
        let(:external_id) { "unknown-id" }

        it "returns a validation error" do
          result = create_integration_collection_mapping(input:, raw: true)

          expect_unprocessable_entity(result, details: {externalId: ["tax_code_not_found"]})
          expect(integration.integration_collection_mappings).to be_empty
        end
      end
    end
  end

  context "with a Fonoa integration" do
    let(:integration) { create(:fonoa_integration, organization:) }
    let(:mapping_type) { "fallback_item" }
    let(:tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "fs_0504020000") }
    let(:external_id) { tax_code.external_id }

    it "creates a mapping on a tax code of the integration" do
      result = create_integration_collection_mapping(input:)

      expect(result).to include("mappingType" => "fallback_item", "externalId" => "fs_0504020000")
      expect(integration.integration_collection_mappings.sole)
        .to be_a(IntegrationCollectionMappings::FonoaCollectionMapping)
    end

    context "when the code is not a tax code of the integration" do
      let(:external_id) { "fs_unknown" }

      it "answers value_is_invalid on externalId" do
        result = create_integration_collection_mapping(input:, raw: true)

        expect_unprocessable_entity(result, details: {externalId: ["value_is_invalid"]})
        expect(integration.integration_collection_mappings).to be_empty
      end
    end
  end

  context "with currencies" do
    let(:input) do
      {
        integrationId: integration.id,
        mappingType: "currencies",
        currencies: [
          {"currencyCode" => "EUR", "currencyExternalCode" => "1000222"}
        ]
      }
    end

    it "updates the mapping" do
      result_data = subject["data"]["createIntegrationCollectionMapping"]
      expect(result_data["integrationId"]).to eq(integration.id)
      expect(result_data["currencies"]).to eq([{"currencyCode" => "EUR", "currencyExternalCode" => "1000222"}])
    end
  end

  context "with billing entity" do
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:billing_entity_id) { billing_entity.id }

    it "creates an integration collection mapping with billing entity" do
      result = create_integration_collection_mapping(input:)

      expect(result).to match(
        "id" => be_present,
        "integrationId" => integration.id,
        "mappingType" => mapping_type,
        "externalAccountCode" => external_account_code,
        "externalId" => external_id,
        "externalName" => external_name,
        "currencies" => nil
      )
    end

    context "when billing entity belongs to different organization" do
      let(:billing_entity) { create(:billing_entity, organization: create(:organization)) }

      it "returns an error when billing entity belongs to different organization" do
        result = create_integration_collection_mapping(input:, raw: true)

        expect_graphql_error(result:, message: "Resource not found")
      end
    end
  end
end
