# frozen_string_literal: true

require "rails_helper"

RSpec.describe GroupProperty do
  describe "default scope" do
    let(:billable_metric) { create(:billable_metric) }
    let(:charge) { create(:standard_charge, billable_metric:) }
    let(:group) { Group.create!(billable_metric:, key: "region", value: "europe") }
    let(:other_group) { Group.create!(billable_metric:, key: "region", value: "usa") }
    let(:kept_property) { described_class.create!(charge:, group:, values: {amount: "10"}) }
    let(:discarded_property) { described_class.create!(charge:, group: other_group, values: {amount: "20"}) }

    before do
      kept_property
      discarded_property.discard!
    end

    it "hides discarded group properties" do
      expect(described_class.all).to eq([kept_property])
      expect(described_class.with_discarded).to match_array([kept_property, discarded_property])
    end
  end
end
