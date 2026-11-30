# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::IntegrationCollectionMappingsResolver do
  let(:required_permission) { "organization:integrations:view" }
  let(:query) do
    <<~GQL
      query($integrationId: ID!) {
        integrationCollectionMappings(integrationId: $integrationId) {
          collection { id mappingType externalId taxCode taxNexus taxType currencies { currencyCode currencyExternalCode } taxCodeError }
          metadata { currentPage, totalCount }
        }
      }
    GQL
  end

  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:collection_mapping) { create(:netsuite_collection_mapping, integration:) }

  before { collection_mapping }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:view"

  it "returns a list of mappings" do
    result = execute_query(query:, variables: {integrationId: integration.id})

    integration_collection_mappings_response = result["data"]["integrationCollectionMappings"]

    mapping = integration_collection_mappings_response["collection"].sole
    expect(mapping["id"]).to eq(collection_mapping.id)
    expect(mapping["mappingType"]).to eq(collection_mapping.mapping_type)
    expect(mapping["externalId"]).to eq("netsuite-123")
    expect(mapping["taxCode"]).to eq("tax-code-1")
    expect(mapping["taxNexus"]).to eq("tax-nexus-1")
    expect(mapping["taxType"]).to eq("tax-type-1")
    expect(mapping["currencies"]).to be_nil
    expect(mapping["taxCodeError"]).to be_nil

    expect(integration_collection_mappings_response["metadata"]["currentPage"]).to eq(1)
    expect(integration_collection_mappings_response["metadata"]["totalCount"]).to eq(1)
  end

  context "when a currency mapping" do
    let(:collection_mapping) { create(:netsuite_currencies_mapping, integration:) }

    it do
      result = execute_query(query:, variables: {integrationId: integration.id})

      integration_collection_mappings_response = result["data"]["integrationCollectionMappings"]

      mapping = integration_collection_mappings_response["collection"].sole
      expect(mapping["id"]).to eq(collection_mapping.id)
      expect(mapping["mappingType"]).to eq("currencies")
      expect(mapping["externalId"]).to be_nil
      expect(mapping["taxCode"]).to be_nil

      expect(mapping["currencies"]).to contain_exactly(
        {"currencyCode" => "EUR", "currencyExternalCode" => "3"},
        {"currencyCode" => "USD", "currencyExternalCode" => "7"}
      )
    end
  end

  context "when a xero collection mapping" do
    let(:integration) { create(:xero_integration, organization:) }
    let(:collection_mapping) { create(:xero_collection_mapping, integration:) }

    it "returns null for the netsuite only fields" do
      result = execute_query(query:, variables: {integrationId: integration.id})

      expect(result["errors"]).to be_nil
      expect(result["data"]["integrationCollectionMappings"]["collection"].sole).to eq(
        "id" => collection_mapping.id,
        "mappingType" => collection_mapping.mapping_type,
        "externalId" => "xero-123",
        "taxCode" => nil,
        "taxNexus" => nil,
        "taxType" => nil,
        "currencies" => nil,
        "taxCodeError" => nil
      )
    end
  end

  context "when a quickbooks collection mapping" do
    let(:integration) { create(:quickbooks_integration, organization:) }
    let(:collection_mapping) { create(:quickbooks_collection_mapping, integration:) }

    it "returns null for the netsuite only fields" do
      result = execute_query(query:, variables: {integrationId: integration.id})

      expect(result["errors"]).to be_nil
      expect(result["data"]["integrationCollectionMappings"]["collection"].sole).to eq(
        "id" => collection_mapping.id,
        "mappingType" => collection_mapping.mapping_type,
        "externalId" => "quickbooks-123",
        "taxCode" => nil,
        "taxNexus" => nil,
        "taxType" => nil,
        "currencies" => nil,
        "taxCodeError" => nil
      )
    end
  end

  context "when a quickbooks tax mapping saved on a 0% tax code" do
    let(:integration) { create(:quickbooks_integration, organization:) }
    let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: "0") }
    let(:collection_mapping) do
      create(:quickbooks_collection_mapping, integration:, mapping_type: :tax,
        settings: {"external_id" => tax_code.external_id})
    end

    it "returns a null taxCodeError while the stored code stays at 0%" do
      result = execute_query(query:, variables: {integrationId: integration.id})

      expect(result["errors"]).to be_nil
      expect(result["data"]["integrationCollectionMappings"]["collection"].sole["taxCodeError"]).to be_nil
    end

    it "returns tax_rate_must_be_zero once the stored code gets a rate" do
      tax_code.update!(tax_rate: "8.375")

      result = execute_query(query:, variables: {integrationId: integration.id})

      expect(result["errors"]).to be_nil
      mapping = result["data"]["integrationCollectionMappings"]["collection"].sole
      expect(mapping["id"]).to eq(collection_mapping.id)
      expect(mapping["taxCodeError"]).to eq("tax_rate_must_be_zero")
    end
  end

  context "when the integration id is not provided" do
    it "returns an error" do
      result = execute_query(query:)
      expect(result["errors"]).to eq([
        {
          "extensions" => {
            "problems" =>
             [
               {"explanation" => "Expected value to not be null", "path" => []}
             ],
            "value" => nil
          },
          "locations" => [{"column" => 7, "line" => 1}],
          "message" => "Variable $integrationId of type ID! was provided invalid value"
        }
      ])
    end
  end
end
