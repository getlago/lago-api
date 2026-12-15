# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCollectionMappings::FonoaCollectionMapping do
  describe "validations" do
    describe "external_id validation" do
      subject(:mapping) { build(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {"external_id" => external_id}) }

      let(:integration) { create(:fonoa_integration) }
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax) }
      let(:external_id) { tax_code.external_id }

      context "with a tax code of the integration" do
        it { is_expected.to be_valid }
      end

      context "with an unknown code" do
        let(:external_id) { "unknown-code" }

        it "is invalid" do
          expect(mapping).not_to be_valid
          expect(mapping.errors.where(:external_id, "value_is_invalid")).to be_present
        end
      end

      context "with a tax code of another Fonoa integration" do
        let(:external_id) do
          create(:integration_item, integration: create(:fonoa_integration), item_type: :tax).external_id
        end

        it "is invalid" do
          expect(mapping).not_to be_valid
          expect(mapping.errors.where(:external_id, "value_is_invalid")).to be_present
        end
      end

      context "with the code of a standard item of the integration" do
        let(:external_id) { create(:integration_item, integration:, item_type: :standard).external_id }

        it "is invalid" do
          expect(mapping).not_to be_valid
          expect(mapping.errors.where(:external_id, "value_is_invalid")).to be_present
        end
      end

      context "with a nil code" do
        let(:external_id) { nil }

        it "is invalid" do
          expect(mapping).not_to be_valid
          expect(mapping.errors.where(:external_id, "value_is_invalid")).to be_present
        end
      end

      context "with a currencies mapping" do
        subject(:mapping) do
          build(:fonoa_collection_mapping, integration:, mapping_type: :currencies, settings: {"currencies" => {"EUR" => "1"}})
        end

        it { is_expected.to be_valid }
      end

      context "with an account mapping and a code that is not a tax code" do
        subject(:mapping) { build(:fonoa_collection_mapping, integration:, mapping_type: :account, settings: {"external_id" => "4000"}) }

        it { is_expected.to be_valid }
      end

      context "with a saved mapping whose code item was deleted" do
        let(:saved_mapping) do
          tax_code
          create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {"external_id" => tax_code.external_id}).tap do
            tax_code.destroy!
          end.reload
        end

        it "stays valid when only external_name changes" do
          saved_mapping.external_name = "Renamed"

          expect(saved_mapping).to be_valid
        end

        it "is invalid when external_id changes to an unknown code" do
          saved_mapping.external_id = "unknown-code"

          expect(saved_mapping).not_to be_valid
          expect(saved_mapping.errors.where(:external_id, "value_is_invalid")).to be_present
        end
      end
    end
  end
end
