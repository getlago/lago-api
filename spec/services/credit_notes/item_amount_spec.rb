# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::ItemAmount do
  describe ".parse" do
    it "keeps the assigned whole cents for a split item" do
      amount = described_class.new(12, "12.5".to_d)
      expect(described_class.parse(amount)).to eq(amount)
    end

    it "rounds normal inputs and retains their precision" do
      expect(described_class.parse("12.5")).to eq(described_class.new(13, "12.5".to_d))
      expect(described_class.parse(12)).to eq(described_class.new(12, 12.to_d))
      expect(described_class.parse(nil)).to eq(described_class.new(0, 0.to_d))
    end

    it "rejects malformed, non-finite and structured input" do
      ["invalid", "NaN", "Infinity", {cents: 12, precise_cents: "12.5"}].each do |value|
        expect(described_class.parse(value)).to be_nil
      end
    end
  end
end
