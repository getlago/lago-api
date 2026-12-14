# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::ImportTaxCodesService do
  subject(:result) { described_class.call(integration_id:, codes:, dry_run:) }

  let(:integration) { create(:fonoa_integration) }
  let(:integration_id) { integration.id }
  let(:dry_run) { true }
  let(:codes) do
    [
      {code: " fs_0504020000 ", label: " Food "},
      {code: "fs_0504060000", label: "Drinks"}
    ]
  end

  def tax_codes_of(record)
    record.integration_items.where(item_type: :tax).pluck(:external_id)
  end

  context "with a dry run" do
    it "returns the additions and writes nothing" do
      expect(result).to be_success
      expect(result.added).to eq(%w[fs_0504020000 fs_0504060000])
      expect(result.removed).to eq([])
      expect(result.tax_items).to be_nil
      expect(IntegrationItem.count).to eq(0)
    end
  end

  context "when applying" do
    let(:dry_run) { false }

    it "creates the tax items with their code and label" do
      expect(result).to be_success
      expect(result.tax_items.map { [it.external_id, it.external_name, it.item_type] }).to match_array(
        [["fs_0504020000", "Food", "tax"], ["fs_0504060000", "Drinks", "tax"]]
      )
    end

    context "when a previous import exists" do
      let(:other_integration) { create(:fonoa_integration, code: "other") }

      before do
        create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old")
        create(:integration_item, integration:, item_type: :tax, external_id: "fs_0504020000", external_name: "Stale")
        create(:integration_item, integration:, item_type: :standard, external_id: "std")
        create(:integration_item, integration: other_integration, item_type: :tax, external_id: "other_code")
      end

      it "removes missing codes and keeps other items" do
        expect(result.added).to eq(%w[fs_0504060000])
        expect(result.removed).to eq(%w[old_code])
        expect(tax_codes_of(integration)).to match_array(%w[fs_0504020000 fs_0504060000])
        expect(integration.integration_items.where(item_type: :standard).pluck(:external_id)).to eq(%w[std])
        expect(tax_codes_of(other_integration)).to eq(%w[other_code])
        expect(integration.integration_items.find_by(external_id: "fs_0504020000").external_name).to eq("Food")
      end
    end
  end

  context "when the integration does not exist" do
    let(:integration_id) { SecureRandom.uuid }

    it "fails with not found" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("integration")
    end
  end

  context "when the integration is not a Fonoa one" do
    let(:integration) { create(:anrok_integration) }
    let(:dry_run) { false }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "fails and changes nothing" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({integration_id: ["value_is_invalid"]})
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end

  context "when a code is blank" do
    let(:dry_run) { false }
    let(:codes) { [{code: "fs_1", label: "A"}, {code: "  ", label: "B"}] }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "fails and changes nothing" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({code: ["value_is_mandatory"]})
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end

  context "when a code is duplicated" do
    let(:dry_run) { false }
    let(:codes) { [{code: "fs_1", label: "A"}, {code: " fs_1", label: "B"}] }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "fails and changes nothing" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({code: ["value_already_exist"]})
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end
end
