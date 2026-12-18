# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::ItemAmount do
  describe ".split" do
    subject(:split) { described_class.split(items, requested:, total: 6) }

    let(:items) { [{fee_id: "a", amount_cents: 3}, {fee_id: "b", amount_cents: 3}] }
    let(:requested) { 5 }

    it "keeps the remaining half-cent on a fee whose rounded balance is exhausted" do
      credit, remainder = split
      expect(credit).to eq([
        {fee_id: "a", amount_cents: described_class.new(3, "2.5".to_d)},
        {fee_id: "b", amount_cents: described_class.new(2, "2.5".to_d)}
      ])
      expect(remainder).to eq([
        {fee_id: "a", amount_cents: described_class.new(0, "0.5".to_d)},
        {fee_id: "b", amount_cents: described_class.new(1, "0.5".to_d)}
      ])
    end

    context "when crediting the whole invoice" do
      let(:requested) { 6 }

      it "leaves no remainder items" do
        expect(split.last).to be_empty
      end
    end
  end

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
