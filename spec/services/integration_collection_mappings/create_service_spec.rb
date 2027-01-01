# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCollectionMappings::CreateService do
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:add_on) { create(:add_on, organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  describe "#call" do
    subject(:service_call) { described_class.call(organization:, params: create_args) }

    let(:create_args) do
      {
        mapping_type: :fallback_item,
        integration_id: integration.id,
        tax_nexus: "123",
        tax_code: "456",
        tax_type: "tax-type-1"
      }
    end

    context "without validation errors" do
      it "creates an integration" do
        expect { service_call }.to change(IntegrationCollectionMappings::NetsuiteCollectionMapping, :count).by(1)

        integration_collection_mapping =
          IntegrationCollectionMappings::NetsuiteCollectionMapping.order(:created_at).last

        expect(integration_collection_mapping.organization).to eq(organization)
        expect(integration_collection_mapping.mapping_type).to eq("fallback_item")
        expect(integration_collection_mapping.integration_id).to eq(integration.id)
        expect(integration_collection_mapping.tax_nexus).to eq(create_args[:tax_nexus])
        expect(integration_collection_mapping.tax_code).to eq(create_args[:tax_code])
        expect(integration_collection_mapping.tax_type).to eq(create_args[:tax_type])
      end

      it "returns an integration collection mapping in result object" do
        result = service_call

        expect(result.integration_collection_mapping).to be_a(IntegrationCollectionMappings::NetsuiteCollectionMapping)
      end
    end

    context "with billing entity" do
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:create_args) do
        {
          mapping_type: :fallback_item,
          integration_id: integration.id,
          billing_entity_id: billing_entity.id,
          tax_nexus: "123",
          tax_code: "456",
          tax_type: "tax-type-1"
        }
      end

      it "creates an integration collection mapping with billing entity" do
        expect { service_call }.to change(IntegrationCollectionMappings::NetsuiteCollectionMapping, :count).by(1)

        integration_collection_mapping =
          IntegrationCollectionMappings::NetsuiteCollectionMapping.order(:created_at).last

        expect(integration_collection_mapping.billing_entity).to eq(billing_entity)
      end
    end

    context "when the integration belongs to another organization" do
      let(:other_organization) { create(:organization) }
      let(:integration) { create(:netsuite_integration, organization: other_organization) }

      it "returns a not found error" do
        expect(service_call).not_to be_success
        expect(service_call.error).to be_a(BaseService::NotFoundFailure)
        expect(service_call.error.message).to eq("integration_not_found")
      end
    end

    context "with invalid billing entity" do
      let(:other_organization) { create(:organization) }
      let(:billing_entity) { create(:billing_entity, organization: other_organization) }
      let(:create_args) do
        {
          mapping_type: :fallback_item,
          integration_id: integration.id,
          billing_entity_id: billing_entity.id
        }
      end

      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("billing_entity_not_found")
      end
    end

    context "with non-existent billing entity" do
      let(:create_args) do
        {
          mapping_type: :fallback_item,
          integration_id: integration.id,
          billing_entity_id: "non-existent-id"
        }
      end

      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("billing_entity_not_found")
      end
    end

    context "with validation error" do
      let(:create_args) do
        {
          mappable_type: "AddOn",
          mappable_id: add_on.id
        }
      end

      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("integration_not_found")
      end
    end

    context "with invalid currencies format" do
      let(:create_args) do
        {
          mapping_type: :currencies,
          integration_id: integration.id,
          currencies: {yolo: true}
        }
      end

      it "returns validation errors for invalid currencies format" do
        result = service_call

        expect(result.error.messages[:currencies]).to eq ["invalid_format"]
      end
    end

    context "with a QuickBooks tax mapping" do
      let(:integration) { create(:quickbooks_integration, organization:) }
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate:) }
      let(:tax_rate) { "0" }
      let(:create_args) do
        {
          mapping_type: :tax,
          integration_id: integration.id,
          external_id: tax_code.external_id,
          external_name: "Lago Tax"
        }
      end

      context "when the tax code has a 0% rate" do
        it "stores the tax code id" do
          result = service_call

          expect(result).to be_success
          expect(result.integration_collection_mapping.reload).to have_attributes(
            mapping_type: "tax",
            external_id: tax_code.external_id
          )
        end
      end

      context "when the tax code has a non-zero rate" do
        let(:tax_rate) { "8.0" }

        it "returns a validation error and creates nothing" do
          tax_code

          expect { service_call }.not_to change(IntegrationCollectionMappings::BaseCollectionMapping, :count)
          expect(service_call.error.messages[:external_id]).to eq(["tax_rate_must_be_zero"])
        end
      end

      context "when the id is not a stored tax code" do
        let(:create_args) { {mapping_type: :tax, integration_id: integration.id, external_id: "unknown-id"} }

        it "returns a validation error and creates nothing" do
          expect { service_call }.not_to change(IntegrationCollectionMappings::BaseCollectionMapping, :count)
          expect(service_call.error.messages[:external_id]).to eq(["tax_code_not_found"])
        end
      end
    end

    context "with a Netsuite tax mapping on an id that is not stored" do
      let(:create_args) { {mapping_type: :tax, integration_id: integration.id, external_id: "unknown-id"} }

      it "creates the mapping without checking tax codes" do
        expect { service_call }.to change(IntegrationCollectionMappings::NetsuiteCollectionMapping, :count).by(1)
        expect(service_call.error).to be_nil
      end
    end

    context "with a Fonoa integration" do
      let(:integration) { create(:fonoa_integration, organization:) }
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax) }
      let(:create_args) do
        {mapping_type: :fallback_item, integration_id: integration.id, external_id: tax_code.external_id}
      end

      it "stores the tax code" do
        result = service_call

        expect(result).to be_success
        expect(result.integration_collection_mapping).to be_a(IntegrationCollectionMappings::FonoaCollectionMapping)
        expect(result.integration_collection_mapping.reload.external_id).to eq(tax_code.external_id)
      end

      context "when the code is not a stored tax code" do
        let(:create_args) { {mapping_type: :tax, integration_id: integration.id, external_id: "unknown-code"} }

        it "returns a validation error and creates nothing" do
          expect { service_call }.not_to change(IntegrationCollectionMappings::BaseCollectionMapping, :count)
          expect(service_call.error.messages[:external_id]).to eq(["value_is_invalid"])
        end
      end
    end

    context "with an Anrok integration and a free text id" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:create_args) { {mapping_type: :tax, integration_id: integration.id, external_id: "xx_123"} }

      it "saves the mapping" do
        result = service_call

        expect(result).to be_success
        expect(result.integration_collection_mapping.reload.external_id).to eq("xx_123")
      end
    end

    context "with a Stripe invoicing integration" do
      let(:integration) { create(:stripe_invoicing_integration, organization:) }
      let(:create_args) do
        {mapping_type: :prepaid_credit, integration_id: integration.id, external_id: "prod_123", external_name: "Credits"}
      end

      it "maps prepaid credits to the Stripe product" do
        expect { service_call }.to change(IntegrationCollectionMappings::StripeCollectionMapping, :count).by(1)

        expect(service_call.integration_collection_mapping).to have_attributes(
          integration:,
          mapping_type: "prepaid_credit",
          external_id: "prod_123",
          external_name: "Credits"
        )
      end

      context "when the mapping type is not prepaid credits" do
        let(:create_args) { {mapping_type: :coupon, integration_id: integration.id, external_id: "prod_123"} }

        it "returns a validation error and creates nothing" do
          expect { service_call }.not_to change(IntegrationCollectionMappings::BaseCollectionMapping, :count)

          expect(service_call.error).to be_a(BaseService::ValidationFailure)
          expect(service_call.error.messages[:mapping_type]).to eq(["value_is_invalid"])
        end
      end
    end
  end
end
