# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationMappings::UpdateService do
  let(:integration_mapping) { create(:netsuite_mapping, integration:) }
  let(:integration) { create(:netsuite_integration, organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  before_all do
    create_default(:add_on)
  end

  describe "#call" do
    subject(:service_call) { described_class.call(integration_mapping:, params: update_args) }

    before { integration_mapping }

    let(:update_args) do
      {
        external_id: "456",
        external_name: "Name1",
        external_account_code: "code-2"
      }
    end

    context "without validation errors" do
      it "updates an integration mapping" do
        service_call

        integration_mapping = IntegrationMappings::NetsuiteMapping.order(:updated_at).last

        expect(integration_mapping.external_id).to eq("456")
        expect(integration_mapping.external_name).to eq("Name1")
        expect(integration_mapping.external_account_code).to eq("code-2")
      end

      it "returns an integration mapping in result object" do
        result = service_call

        expect(result.integration_mapping).to be_a(IntegrationMappings::NetsuiteMapping)
      end
    end

    context "with a Fonoa mapping" do
      let(:integration) { create(:fonoa_integration, organization:) }
      let(:previous_code) { create(:integration_item, integration:, item_type: :tax) }
      let(:integration_mapping) do
        create(:fonoa_mapping, integration:, settings: {"external_id" => previous_code.external_id, "external_name" => "Old"})
      end
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax) }
      let(:update_args) { {external_id: tax_code.external_id, external_name: "New"} }

      it "stores the new tax code" do
        result = service_call

        expect(result).to be_success
        expect(result.integration_mapping).to be_a(IntegrationMappings::FonoaMapping)
        expect(integration_mapping.reload).to have_attributes(external_id: tax_code.external_id, external_name: "New")
      end

      context "when the new code is not a stored tax code" do
        let(:update_args) { {external_id: "unknown-code", external_name: "New"} }

        it "returns a validation error and changes nothing" do
          result = service_call

          expect(result.error.messages[:external_id]).to eq(["value_is_invalid"])
          expect(integration_mapping.reload).to have_attributes(external_id: previous_code.external_id, external_name: "Old")
        end
      end

      context "when the stored code item was removed and another field changes" do
        let(:update_args) { {external_name: "New"} }

        before { previous_code.destroy! }

        it "updates the mapping" do
          expect(service_call).to be_success
          expect(integration_mapping.reload.external_name).to eq("New")
        end
      end
    end

    context "with an Anrok mapping and a free text id" do
      let(:integration) { create(:anrok_integration, organization:) }
      let(:integration_mapping) { create(:anrok_mapping, integration:) }
      let(:update_args) { {external_id: "xx_123"} }

      it "saves the mapping" do
        expect(service_call).to be_success
        expect(integration_mapping.reload.external_id).to eq("xx_123")
      end
    end
  end
end
