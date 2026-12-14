# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationItem do
  subject(:integration_item) { build(:integration_item) }

  it_behaves_like "paper_trail traceable"

  it { is_expected.to belong_to(:integration).class_name("Integrations::BaseIntegration") }
  it { is_expected.to belong_to(:organization) }
  it { is_expected.to validate_presence_of(:external_id) }
  it { is_expected.to define_enum_for(:item_type).with_values(%i[standard tax account customer]) }

  it "validates uniqueness of external id" do
    expect(integration_item).to validate_uniqueness_of(:external_id).scoped_to([:integration_id, :item_type])
  end

  describe "#tax_rate" do
    it "keeps the exact decimal rate of a tax code and defaults to nil" do
      zero_rate = create(:integration_item, item_type: :tax, tax_rate: "0.0")
      rated = create(:integration_item, item_type: :tax, tax_rate: "8.375")

      expect(zero_rate.reload.tax_rate).to eq(0)
      expect(zero_rate.tax_rate).to be_a(BigDecimal)
      expect(rated.reload.tax_rate).to eq(BigDecimal("8.375"))
      expect(create(:integration_item, item_type: :tax, tax_rate: "0.000001").reload.tax_rate).to eq(BigDecimal("0.000001"))
      expect(create(:integration_item).reload.tax_rate).to be_nil
    end
  end
end
