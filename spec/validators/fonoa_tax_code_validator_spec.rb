# frozen_string_literal: true

require "rails_helper"

RSpec.describe FonoaTaxCodeValidator do
  subject(:validator) { described_class.new(attributes: [:external_id]) }

  let(:integration) { create(:fonoa_integration) }
  let(:mapping) { build(:fonoa_mapping, integration:, organization: integration.organization, external_id:) }
  let(:external_id) { "fs_0504020000" }

  before do
    create(:integration_item, integration:, organization: integration.organization, item_type: :tax, external_id: "fs_0504020000")
    validator.validate(mapping)
  end

  context "when the code is imported for the integration" do
    it "is valid" do
      expect(mapping.errors).to be_empty
    end
  end

  context "when the code is unknown" do
    let(:external_id) { "fs_unknown" }

    it "adds value_is_invalid on the attribute" do
      expect(mapping.errors.details).to eq(external_id: [{error: "value_is_invalid"}])
    end
  end

  context "when the code belongs to another integration" do
    let(:mapping) do
      other = create(:fonoa_integration, organization: integration.organization, code: "other_fonoa")
      build(:fonoa_mapping, integration: other, organization: integration.organization, external_id:)
    end

    it "adds value_is_invalid on the attribute" do
      expect(mapping.errors.details).to eq(external_id: [{error: "value_is_invalid"}])
    end
  end

  context "when the item is not a tax code" do
    let(:external_id) { "item_1" }

    before do
      create(:integration_item, integration:, organization: integration.organization, item_type: :standard, external_id: "item_1")
      mapping.errors.clear
      validator.validate(mapping)
    end

    it "adds value_is_invalid on the attribute" do
      expect(mapping.errors.details).to eq(external_id: [{error: "value_is_invalid"}])
    end
  end
end
