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

  describe ".parse_unit_precise_amount" do
    it "keeps a decimal string exactly" do
      expect(described_class.parse_unit_precise_amount("90.32")).to eq(BigDecimal("90.32"))
    end

    it "parses a Numeric" do
      expect(described_class.parse_unit_precise_amount(12)).to eq(BigDecimal("12"))
    end

    it "returns zero for nil and blank input" do
      expect(described_class.parse_unit_precise_amount(nil)).to eq(0)
      expect(described_class.parse_unit_precise_amount("")).to eq(0)
    end

    it "returns zero for unparsable input" do
      expect(described_class.parse_unit_precise_amount("abc")).to eq(0)
    end

    it "returns zero for NaN and Infinity" do
      expect(described_class.parse_unit_precise_amount("NaN")).to eq(0)
      expect(described_class.parse_unit_precise_amount("Infinity")).to eq(0)
    end
  end

  describe ".unit_precise_amount_out_of_range?" do
    it "accepts a value of 15 integer digits" do
      expect(described_class.unit_precise_amount_out_of_range?("#{"9" * 15}.99")).to be(false)
    end

    it "refuses a value of 16 integer digits" do
      expect(described_class.unit_precise_amount_out_of_range?("1#{"0" * 15}")).to be(true)
      expect(described_class.unit_precise_amount_out_of_range?("-1e15")).to be(true)
    end

    it "refuses a huge exponent" do
      expect(described_class.unit_precise_amount_out_of_range?("1e200000000")).to be(true)
    end

    it "accepts unparsable input, parsed as zero" do
      expect(described_class.unit_precise_amount_out_of_range?("abc")).to be(false)
      expect(described_class.unit_precise_amount_out_of_range?("Infinity")).to be(false)
      expect(described_class.unit_precise_amount_out_of_range?(nil)).to be(false)
    end
  end
end
