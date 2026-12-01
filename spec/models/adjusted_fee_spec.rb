# frozen_string_literal: true

require "rails_helper"

RSpec.describe AdjustedFee do
  subject(:adjusted_fee) { build(:adjusted_fee) }

  describe "enums" do
    it do
      expect(adjusted_fee).to define_enum_for(:fee_type)
        .with_values(%i[charge add_on subscription credit commitment fixed_charge product credit_purchase])
    end
  end

  describe "ADJUSTED_FEE_TYPES" do
    it { expect(described_class::ADJUSTED_FEE_TYPES).to eq(%i[adjusted_units adjusted_amount]) }
  end
end
