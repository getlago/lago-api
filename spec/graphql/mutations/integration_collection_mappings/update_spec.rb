# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::IntegrationCollectionMappings::Update do
  subject { execute_query(query:, input:) }

  let(:required_permission) { "organization:integrations:update" }
  let(:external_account_code) { Faker::Barcode.ean }
  let(:external_id) { SecureRandom.uuid }
  let(:external_name) { Faker::Commerce.department }
  let(:query) do
    <<-GQL
      mutation($input: UpdateIntegrationCollectionMappingInput!) {
        updateIntegrationCollectionMapping(input: $input) {
          id,
          integrationId,
          mappingType,
          externalAccountCode,
          externalId,
          externalName
          currencies {currencyCode currencyExternalCode}
        }
      }
    GQL
  end
  let(:input) do
    original_mapping_type = integration_collection_mapping.mapping_type
    different_integration = create(:netsuite_integration, organization:)
    different_mapping_type = %i[fallback_item coupon subscription_fee minimum_commitment tax prepaid_credit].reject { |type| type.to_s == original_mapping_type }.sample.to_s

    {
      id: integration_collection_mapping.id,
      integrationId: different_integration.id,
      mappingType: different_mapping_type,
      externalAccountCode: external_account_code,
      externalId: external_id,
      externalName: external_name
    }
  end
  let(:integration_collection_mapping) { create(:netsuite_collection_mapping, integration:) }
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:mapping_type) { %i[fallback_item coupon subscription_fee minimum_commitment tax prepaid_credit].sample.to_s }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "updates a netsuite integration" do
    original_integration_id = integration_collection_mapping.integration_id
    original_mapping_type = integration_collection_mapping.mapping_type

    result = subject

    result_data = result["data"]["updateIntegrationCollectionMapping"]

    # Deprecated fields should be ignored - original values should remain
    expect(result_data["integrationId"]).to eq(original_integration_id)
    expect(result_data["mappingType"]).to eq(original_mapping_type)
    # Other fields should be updated normally
    expect(result_data["externalAccountCode"]).to eq(external_account_code)
    expect(result_data["externalId"]).to eq(external_id)
    expect(result_data["externalName"]).to eq(external_name)
  end

  context "with a QuickBooks tax mapping" do
    let(:integration) { create(:quickbooks_integration, organization:) }
    let(:previous_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: "0") }
    let(:integration_collection_mapping) do
      create(:quickbooks_collection_mapping, integration:, mapping_type: :tax,
        settings: {"external_id" => previous_code.external_id})
    end
    let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate:) }
    let(:tax_rate) { "0" }
    let(:external_id) { tax_code.external_id }
    let(:input) { {id: integration_collection_mapping.id, externalId: external_id, externalName: external_name} }

    it "updates the mapping to a 0% tax code" do
      result_data = subject["data"]["updateIntegrationCollectionMapping"]

      expect(result_data).to include("mappingType" => "tax", "externalId" => tax_code.external_id)
    end

    context "when the tax code has a non-zero rate" do
      let(:tax_rate) { "0.01" }

      it "returns a validation error" do
        expect_unprocessable_entity(subject, details: {externalId: ["tax_rate_must_be_zero"]})
        expect(integration_collection_mapping.reload.external_id).to eq(previous_code.external_id)
      end
    end

    context "when the id is not a stored tax code" do
      let(:external_id) { create(:integration_item, integration:, item_type: :account).external_id }

      it "returns a validation error" do
        expect_unprocessable_entity(subject, details: {externalId: ["tax_code_not_found"]})
        expect(integration_collection_mapping.reload.external_id).to eq(previous_code.external_id)
      end
    end
  end

  context "with a Fonoa fallback item mapping" do
    let(:integration) { create(:fonoa_integration, organization:) }
    let(:integration_collection_mapping) { create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item) }
    let(:input) { {id: integration_collection_mapping.id, externalId: external_id, externalName: external_name} }

    context "with another tax code of the integration" do
      let(:external_id) { create(:integration_item, integration:, item_type: :tax, external_id: "fs_0101010000").external_id }

      it "updates the mapping" do
        result_data = subject["data"]["updateIntegrationCollectionMapping"]

        expect(result_data).to include("mappingType" => "fallback_item", "externalId" => "fs_0101010000")
        expect(integration_collection_mapping.reload.external_id).to eq("fs_0101010000")
      end
    end

    context "when the code is not a tax code of the integration" do
      let(:external_id) { "fs_unknown" }

      it "answers value_is_invalid on externalId" do
        expect_unprocessable_entity(subject, details: {externalId: ["value_is_invalid"]})
        expect(integration_collection_mapping.reload.external_id).to eq("fs_0504020000")
      end
    end
  end

  context "when currencies" do
    let(:integration_collection_mapping) { create(:netsuite_currencies_mapping, integration:) }

    let(:input) do
      {
        id: integration_collection_mapping.id,
        currencies:
      }
    end

    context "when currency_code is duplicated" do
      let(:currencies) do
        [
          {currencyCode: "EUR", currencyExternalCode: "1"},
          {currencyCode: "EUR", currencyExternalCode: "2"},
          {currencyCode: "GBP", currencyExternalCode: "3"},
          {currencyCode: "USD", currencyExternalCode: "4"},
          {currencyCode: "USD", currencyExternalCode: "4"}
        ]
      end

      it "returns a graphql error" do
        result = subject

        expect_graphql_error(result:, message: "duplicated_field")
      end
    end

    context "when currencies is empty" do
      let(:currencies) { [] }

      it "returns a graphql error" do
        result = subject

        expect_unprocessable_entity(result, details: {
          currencies: ["cannot_be_empty"]
        })
      end
    end

    context "when currencies mapping has an empty value" do
      let(:currencies) do
        [
          {currencyCode: "EUR", currencyExternalCode: "1"},
          {currencyCode: "USD", currencyExternalCode: ""}
        ]
      end

      it "returns a graphql error" do
        result = subject

        expect_unprocessable_entity(result, details: {
          currencies: ["invalid_format"]
        })
      end
    end

    context "when mapping is valid" do
      let(:currencies) do
        [
          {"currencyCode" => "EUR", "currencyExternalCode" => "1000222"}
        ]
      end

      it "updates the mapping" do
        result_data = subject["data"]["updateIntegrationCollectionMapping"]
        expect(result_data["id"]).to eq(integration_collection_mapping.id)
        expect(result_data["currencies"]).to eq(currencies)
      end
    end
  end
end
