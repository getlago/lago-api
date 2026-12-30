# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::IntegrationMappings::Update do
  let(:required_permission) { "organization:integrations:update" }
  let(:external_account_code) { Faker::Barcode.ean }
  let(:external_id) { SecureRandom.uuid }
  let(:external_name) { Faker::Commerce.department }
  let(:mutation) do
    <<-GQL
      mutation($input: UpdateIntegrationMappingInput!) {
        updateIntegrationMapping(input: $input) {
          id,
          integrationId,
          mappableId,
          mappableType,
          externalAccountCode,
          externalId,
          externalName
        }
      }
    GQL
  end
  let(:integration_mapping) { create(:netsuite_mapping, integration:, mappable: product, organization:) }
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:product) { create(:product, organization:) }
  let(:mappable) { integration_mapping.mappable }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "updates an integration" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          id: integration_mapping.id,
          integrationId: integration.id,
          mappableId: mappable.id,
          mappableType: "Product",
          externalAccountCode: external_account_code,
          externalId: external_id,
          externalName: external_name
        }
      }
    )

    result_data = result["data"]["updateIntegrationMapping"]

    expect(result_data["integrationId"]).to eq(integration.id)
    expect(result_data["mappableId"]).to eq(mappable.id)
    expect(result_data["mappableType"]).to eq("Product")
    expect(result_data["externalAccountCode"]).to eq(external_account_code)
    expect(result_data["externalId"]).to eq(external_id)
    expect(result_data["externalName"]).to eq(external_name)
  end

  context "with a Fonoa integration" do
    let(:integration) { create(:fonoa_integration, organization:) }
    let(:integration_mapping) { create(:fonoa_mapping, integration:, mappable: product, organization:) }
    let(:input) { {id: integration_mapping.id, externalId: external_id, externalName: external_name} }

    context "with another tax code of the integration" do
      let(:external_id) { create(:integration_item, integration:, item_type: :tax, external_id: "fs_0101010000").external_id }

      it "updates the mapping" do
        result = execute_query(query: mutation, input:)

        expect(result["data"]["updateIntegrationMapping"]).to include("externalId" => "fs_0101010000")
        expect(integration_mapping.reload.external_id).to eq("fs_0101010000")
      end
    end

    context "when the code is not a tax code of the integration" do
      let(:external_id) { "fs_unknown" }

      it "answers value_is_invalid on externalId" do
        result = execute_query(query: mutation, input:)

        expect_unprocessable_entity(result, details: {externalId: ["value_is_invalid"]})
        expect(integration_mapping.reload.external_id).to eq("fs_0504020000")
      end
    end
  end

  context "when the integration mapping belongs to another organization" do
    let(:other_organization) { create(:organization) }
    let(:integration) { create(:netsuite_integration, organization: other_organization) }
    let(:product) { create(:product, organization: other_organization) }

    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: integration_mapping.id,
            externalId: external_id
          }
        }
      )

      expect_graphql_error(result:, message: "Resource not found")
    end
  end
end
