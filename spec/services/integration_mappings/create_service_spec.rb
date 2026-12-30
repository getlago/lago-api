# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationMappings::CreateService do
  let(:integration) { create(:netsuite_integration, organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:add_on) { create(:add_on, organization:) }

  describe "#call" do
    subject(:service_call) { described_class.call(organization:, params: create_args) }

    let(:create_args) do
      {
        mappable_type: "AddOn",
        mappable_id: add_on.id,
        integration_id: integration.id,
        external_id: "external_123"
      }
    end

    context "without validation errors" do
      it "creates an integration" do
        expect { service_call }.to change(IntegrationMappings::NetsuiteMapping, :count).by(1)

        integration_mapping = IntegrationMappings::NetsuiteMapping.order(:created_at).last

        expect(integration_mapping.mappable_type).to eq("AddOn")
        expect(integration_mapping.mappable_id).to eq(add_on.id)
        expect(integration_mapping.integration_id).to eq(integration.id)
      end

      it "returns an integration mapping in result object" do
        result = service_call

        expect(result.integration_mapping).to be_a(IntegrationMappings::NetsuiteMapping)
      end

      context "with billing entity" do
        let(:billing_entity) { create(:billing_entity, organization:) }
        let(:create_args) do
          {
            mappable_type: "AddOn",
            mappable_id: add_on.id,
            integration_id: integration.id,
            billing_entity_id: billing_entity.id,
            external_id: "external_123"
          }
        end

        it "creates an integration mapping with billing entity" do
          expect { service_call }.to change(IntegrationMappings::NetsuiteMapping, :count).by(1)

          integration_mapping = IntegrationMappings::NetsuiteMapping.order(:created_at).last

          expect(integration_mapping.mappable_type).to eq("AddOn")
          expect(integration_mapping.mappable_id).to eq(add_on.id)
          expect(integration_mapping.integration_id).to eq(integration.id)
          expect(integration_mapping.billing_entity_id).to eq(billing_entity.id)
          expect(integration_mapping.external_id).to eq("external_123")
        end

        context "when billing entity belongs to different organization" do
          let(:billing_entity) { create(:billing_entity, organization: create(:organization)) }

          it "returns an error" do
            expect(service_call).not_to be_success
            expect(service_call.error).to be_a(BaseService::NotFoundFailure)
            expect(service_call.error.message).to eq("billing_entity_not_found")
          end
        end
      end

      context "with a Product" do
        let(:integration) { create(:anrok_integration, organization:) }
        let(:product) { create(:product, organization:) }
        let(:create_args) do
          {
            mappable_type: "Product",
            mappable_id: product.id,
            integration_id: integration.id,
            external_id: "external_123"
          }
        end

        it "creates the integration mapping" do
          expect { service_call }.to change(IntegrationMappings::AnrokMapping, :count).by(1)

          expect(service_call.integration_mapping).to have_attributes(
            organization:,
            integration:,
            mappable: product
          )
        end

        context "when the Product belongs to another organization" do
          let(:other_organization) { create(:organization) }
          let(:product) { create(:product, organization: other_organization) }

          it "returns a not found error" do
            expect(service_call).not_to be_success
            expect(service_call.error).to be_a(BaseService::NotFoundFailure)
            expect(service_call.error.message).to eq("product_not_found")
          end
        end
      end

      context "with a Tax" do
        let(:integration) { create(:xero_integration, organization:) }
        let(:tax) { create(:tax, organization:) }
        let(:create_args) do
          {
            mappable_type: "Tax",
            mappable_id: tax.id,
            integration_id: integration.id,
            external_id: "OUTPUT2"
          }
        end

        it "creates the integration mapping" do
          expect { service_call }.to change(IntegrationMappings::XeroMapping, :count).by(1)

          expect(service_call.integration_mapping).to have_attributes(
            organization:,
            integration:,
            mappable: tax,
            external_id: "OUTPUT2"
          )
        end

        context "when the Tax belongs to another organization" do
          let(:other_organization) { create(:organization) }
          let(:tax) { create(:tax, organization: other_organization) }

          it "returns a not found error" do
            expect(service_call).not_to be_success
            expect(service_call.error).to be_a(BaseService::NotFoundFailure)
            expect(service_call.error.message).to eq("tax_not_found")
          end
        end

        context "when the integration is not Xero" do
          let(:integration) { create(:netsuite_integration, organization:) }

          it "returns a validation error" do
            expect(service_call).not_to be_success
            expect(service_call.error).to be_a(BaseService::ValidationFailure)
            expect(service_call.error.messages[:mappable_type]).to eq(["value_is_invalid"])
          end
        end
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

    context "with a Fonoa integration" do
      let(:integration) { create(:fonoa_integration, organization:) }
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax) }
      let(:create_args) do
        {
          mappable_type: "AddOn",
          mappable_id: add_on.id,
          integration_id: integration.id,
          external_id: tax_code.external_id
        }
      end

      it "stores the tax code" do
        result = service_call

        expect(result).to be_success
        expect(result.integration_mapping).to be_a(IntegrationMappings::FonoaMapping)
        expect(result.integration_mapping.reload.external_id).to eq(tax_code.external_id)
      end

      context "when the code is not a stored tax code" do
        let(:create_args) do
          {mappable_type: "AddOn", mappable_id: add_on.id, integration_id: integration.id, external_id: "unknown-code"}
        end

        it "returns a validation error and creates nothing" do
          expect { service_call }.not_to change(IntegrationMappings::BaseMapping, :count)
          expect(service_call.error.messages[:external_id]).to eq(["value_is_invalid"])
        end
      end
    end

    context "with an Anrok integration and a free text id" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:create_args) do
        {mappable_type: "AddOn", mappable_id: add_on.id, integration_id: integration.id, external_id: "xx_123"}
      end

      it "saves the mapping" do
        result = service_call

        expect(result).to be_success
        expect(result.integration_mapping.reload.external_id).to eq("xx_123")
      end
    end

    context "with a Stripe invoicing integration" do
      let(:integration) { create(:stripe_invoicing_integration, organization:) }
      let(:product) { create(:product, organization:) }
      let(:create_args) do
        {
          mappable_type: "Product",
          mappable_id: product.id,
          integration_id: integration.id,
          external_id: "prod_123",
          external_name: "Telephony"
        }
      end

      it "maps the product to the Stripe product" do
        expect { service_call }.to change(IntegrationMappings::StripeMapping, :count).by(1)

        expect(service_call.integration_mapping).to have_attributes(
          integration:,
          mappable: product,
          external_id: "prod_123",
          external_name: "Telephony"
        )
      end

      context "when the mappable is not a product" do
        let(:create_args) do
          {mappable_type: "AddOn", mappable_id: add_on.id, integration_id: integration.id, external_id: "prod_123"}
        end

        it "returns a validation error and creates nothing" do
          expect { service_call }.not_to change(IntegrationMappings::BaseMapping, :count)

          expect(service_call.error).to be_a(BaseService::ValidationFailure)
          expect(service_call.error.messages[:mappable_type]).to eq(["value_is_invalid"])
        end
      end
    end
  end
end
