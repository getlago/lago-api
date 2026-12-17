# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCollectionMappings::QuickbooksCollectionMapping do
  subject(:mapping) { build(:quickbooks_collection_mapping) }

  describe "#external_id" do
    let(:external_id) { SecureRandom.uuid }

    it "assigns and retrieve a setting" do
      mapping.external_id = external_id
      expect(mapping.external_id).to eq(external_id)
    end
  end

  describe "#external_account_code" do
    let(:external_account_code) { "quickbooks-code-1" }

    it "assigns and retrieve a setting" do
      mapping.external_account_code = external_account_code
      expect(mapping.external_account_code).to eq(external_account_code)
    end
  end

  describe "#external_name" do
    let(:external_name) { "Credits and Discounts" }

    it "assigns and retrieve a setting" do
      mapping.external_name = external_name
      expect(mapping.external_name).to eq(external_name)
    end
  end

  describe "external_id validation" do
    subject(:mapping) do
      build(:quickbooks_collection_mapping, integration:, mapping_type:, settings: {"external_id" => external_id})
    end

    let(:integration) { create(:quickbooks_integration) }
    let(:mapping_type) { :tax }
    let(:tax_rate) { "0" }
    let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate:) }
    let(:external_id) { tax_code.external_id }

    ["0", "0.0"].each do |rate|
      context "with a stored tax code whose tax_rate is #{rate}" do
        let(:tax_rate) { rate }

        it { is_expected.to be_valid }
      end
    end

    [nil, "8.0", "0.01", "0.000001"].each do |rate|
      context "with a stored tax code whose tax_rate is #{rate.inspect}" do
        let(:tax_rate) { rate }

        it "is invalid with tax_rate_must_be_zero" do
          expect(mapping).not_to be_valid
          expect(mapping.errors.where(:external_id, "tax_rate_must_be_zero")).to be_present
        end
      end
    end

    context "with an unknown id" do
      let(:external_id) { "unknown-id" }

      it "is invalid with tax_code_not_found" do
        expect(mapping).not_to be_valid
        expect(mapping.errors.where(:external_id, "tax_code_not_found")).to be_present
      end
    end

    %i[standard account].each do |item_type|
      context "with the id of a #{item_type} item" do
        let(:external_id) { create(:integration_item, integration:, item_type:, tax_rate: "0").external_id }

        it "is invalid with tax_code_not_found" do
          expect(mapping).not_to be_valid
          expect(mapping.errors.where(:external_id, "tax_code_not_found")).to be_present
        end
      end
    end

    context "with a 0% tax code of another integration" do
      let(:external_id) do
        create(:integration_item, integration: create(:quickbooks_integration), item_type: :tax, tax_rate: "0")
          .external_id
      end

      it "is invalid with tax_code_not_found" do
        expect(mapping).not_to be_valid
        expect(mapping.errors.where(:external_id, "tax_code_not_found")).to be_present
      end
    end

    context "with a non-tax mapping type" do
      let(:mapping_type) { :fallback_item }
      let(:external_id) { "unknown-id" }

      it { is_expected.to be_valid }
    end

    context "with a persisted legacy tax mapping pointing at an item id" do
      let(:item) { create(:integration_item, integration:, item_type: :standard) }
      let(:mapping) do
        legacy = build(:quickbooks_collection_mapping, integration:, mapping_type: :tax,
          settings: {"external_id" => item.external_id, "external_name" => "Legacy"})
        legacy.save!(validate: false)
        described_class.find(legacy.id)
      end

      it "stays valid when only external_name changes" do
        mapping.external_name = "Renamed"

        expect(mapping).to be_valid
      end

      it "is invalid when external_id changes to a rated tax code" do
        mapping.external_id = create(:integration_item, integration:, item_type: :tax, tax_rate: "8.0").external_id

        expect(mapping).not_to be_valid
        expect(mapping.errors.where(:external_id, "tax_rate_must_be_zero")).to be_present
      end

      it "is invalid when mapping_type changes to tax from another type" do
        mapping.update_columns(mapping_type: :fallback_item) # rubocop:disable Rails/SkipsModelValidations
        mapping.reload
        mapping.mapping_type = :tax

        expect(mapping).not_to be_valid
        expect(mapping.errors.where(:external_id, "tax_code_not_found")).to be_present
      end
    end
  end

  describe "#tax_code_error" do
    let(:integration) { create(:quickbooks_integration) }
    let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: "0") }
    let(:mapping) do
      create(:quickbooks_collection_mapping, integration:, mapping_type: :tax, settings: {"external_id" => tax_code.external_id})
    end

    it "is nil while the stored tax code has a 0% rate" do
      expect(mapping.tax_code_error).to be_nil
    end

    it "is tax_rate_must_be_zero after a refresh gives the stored code a rate" do
      mapping
      tax_code.update!(tax_rate: "8.375")

      expect(mapping.reload.tax_code_error).to eq("tax_rate_must_be_zero")
    end

    it "is tax_rate_must_be_zero after a refresh stores the code without a rate" do
      mapping
      tax_code.update!(tax_rate: nil)

      expect(mapping.reload.tax_code_error).to eq("tax_rate_must_be_zero")
    end

    it "is tax_code_not_found after a refresh removes the stored code" do
      mapping
      tax_code.destroy!

      expect(mapping.reload.tax_code_error).to eq("tax_code_not_found")
    end

    it "is nil for a non-tax mapping" do
      fallback = create(:quickbooks_collection_mapping, integration:, mapping_type: :fallback_item,
        settings: {"external_id" => "unknown-id"})

      expect(fallback.tax_code_error).to be_nil
    end
  end
end
