# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCollectionMappings::UpdateService do
  let(:integration_collection_mapping) { create(:netsuite_collection_mapping, integration:) }
  let(:integration) { create(:netsuite_integration, organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  describe "#call" do
    subject(:service_call) { described_class.call(integration_collection_mapping:, params: update_args) }

    before { integration_collection_mapping }

    let(:update_args) do
      {
        external_id: "456",
        external_name: "Name1",
        external_account_code: "code-2",
        tax_nexus: "updated-123",
        tax_code: "updated-456",
        tax_type: "updated-tax-type-1"
      }
    end

    context "without validation errors" do
      it "updates an integration collection mapping" do
        service_call

        integration_collection_mapping =
          IntegrationCollectionMappings::NetsuiteCollectionMapping.order(:updated_at).last

        expect(integration_collection_mapping.external_id).to eq("456")
        expect(integration_collection_mapping.external_name).to eq("Name1")
        expect(integration_collection_mapping.external_account_code).to eq("code-2")
        expect(integration_collection_mapping.tax_nexus).to eq(update_args[:tax_nexus])
        expect(integration_collection_mapping.tax_code).to eq(update_args[:tax_code])
        expect(integration_collection_mapping.tax_type).to eq(update_args[:tax_type])
      end

      it "returns an integration collection mapping in result object" do
        result = service_call

        expect(result.integration_collection_mapping).to be_a(IntegrationCollectionMappings::NetsuiteCollectionMapping)
      end
    end

    context "with netsuite currencies mapping" do
      let(:integration_collection_mapping) { create(:netsuite_currencies_mapping) }

      context "with valid currencies format" do
        it "saves the new mapping" do
          update_args[:currencies] = {"USD" => "799344"}
          result = service_call
          expect(result.integration_collection_mapping.reload.currencies).to eq({"USD" => "799344"})
        end
      end

      context "with invalid currencies format" do
        it "returns validation errors for invalid currencies format" do
          update_args[:currencies] = {yolo: true}
          result = service_call

          expect(result.error.messages[:currencies]).to eq ["invalid_format"]
        end
      end
    end

    context "with a QuickBooks tax mapping" do
      let(:integration) { create(:quickbooks_integration, organization:) }
      let(:previous_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: "0") }
      let(:integration_collection_mapping) do
        create(:quickbooks_collection_mapping, integration:, mapping_type: :tax,
          settings: {"external_id" => previous_code.external_id, "external_name" => "Old"})
      end
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate:) }
      let(:tax_rate) { "0.0" }
      let(:update_args) { {external_id: tax_code.external_id, external_name: "Lago Tax"} }

      context "when the new tax code has a 0% rate" do
        it "stores the tax code id" do
          result = service_call

          expect(result).to be_success
          expect(integration_collection_mapping.reload).to have_attributes(
            external_id: tax_code.external_id,
            external_name: "Lago Tax"
          )
        end
      end

      context "when the new tax code has no sales rate" do
        let(:tax_rate) { nil }

        it "returns a validation error and changes nothing" do
          result = service_call

          expect(result.error.messages[:external_id]).to eq(["tax_rate_must_be_zero"])
          expect(integration_collection_mapping.reload).to have_attributes(
            external_id: previous_code.external_id,
            external_name: "Old"
          )
        end
      end

      context "when the new id is not a stored tax code" do
        let(:update_args) { {external_id: "unknown-id"} }

        it "returns a validation error and changes nothing" do
          result = service_call

          expect(result.error.messages[:external_id]).to eq(["tax_code_not_found"])
          expect(integration_collection_mapping.reload.external_id).to eq(previous_code.external_id)
        end
      end
    end

    context "with a Netsuite tax mapping on an id that is not stored" do
      let(:integration_collection_mapping) { create(:netsuite_collection_mapping, integration:, mapping_type: :tax) }

      it "updates the mapping without checking tax codes" do
        result = service_call

        expect(result).to be_success
        expect(integration_collection_mapping.reload.external_id).to eq("456")
      end
    end

    context "with a Fonoa mapping" do
      let(:integration) { create(:fonoa_integration, organization:) }
      let(:previous_code) { create(:integration_item, integration:, item_type: :tax) }
      let(:integration_collection_mapping) do
        create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item,
          settings: {"external_id" => previous_code.external_id, "external_name" => "Old"})
      end
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax) }
      let(:update_args) { {external_id: tax_code.external_id, external_name: "New"} }

      it "stores the new tax code" do
        result = service_call

        expect(result).to be_success
        expect(result.integration_collection_mapping).to be_a(IntegrationCollectionMappings::FonoaCollectionMapping)
        expect(integration_collection_mapping.reload).to have_attributes(
          external_id: tax_code.external_id,
          external_name: "New"
        )
      end

      context "when the new code is not a stored tax code" do
        let(:update_args) { {external_id: "unknown-code", external_name: "New"} }

        it "returns a validation error and changes nothing" do
          result = service_call

          expect(result.error.messages[:external_id]).to eq(["value_is_invalid"])
          expect(integration_collection_mapping.reload).to have_attributes(
            external_id: previous_code.external_id,
            external_name: "Old"
          )
        end
      end

      context "when the stored code item was removed and another field changes" do
        let(:update_args) { {external_name: "New"} }

        before { previous_code.destroy! }

        it "updates the mapping" do
          expect(service_call).to be_success
          expect(integration_collection_mapping.reload.external_name).to eq("New")
        end
      end
    end

    context "with an Anrok mapping and a free text id" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:integration_collection_mapping) { create(:anrok_collection_mapping, integration:) }
      let(:update_args) { {external_id: "xx_123"} }

      it "saves the mapping" do
        expect(service_call).to be_success
        expect(integration_collection_mapping.reload.external_id).to eq("xx_123")
      end
    end
  end
end
