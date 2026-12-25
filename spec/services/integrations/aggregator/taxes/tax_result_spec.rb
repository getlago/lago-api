# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Taxes::TaxResult do
  describe ".index_first_by" do
    subject(:index) { described_class.index_first_by(fees, key:) }

    let(:key) { :item_key }
    let(:item_id) { "d58d56d4-520b-441a-a978-4d656c8bd59a" }
    let(:integer_result) do
      described_class.new(item_key: 1, item_id:, item_code: nil, amount_cents: 100, tax_amount_cents: 10, tax_breakdown: [])
    end
    let(:float_result) { integer_result.with(item_key: 1.0, tax_amount_cents: 20) }
    let(:fees) { [float_result, integer_result] }

    it "keeps the first result when an integral float precedes its integer equivalent" do
      expect(index).to eq({1 => float_result})
    end

    context "when the integer comes first" do
      let(:fees) { [integer_result, float_result] }

      it "keeps the integer result" do
        expect(index).to eq({1 => integer_result})
      end
    end

    context "when indexing by item ID" do
      let(:key) { :item_id }

      it "keeps the first result for the UUID and returns nil for a missing ID" do
        expect(index).to eq({item_id => float_result})
        expect(index["f7865866-b311-496a-8105-65a1799cd087"]).to be_nil
      end
    end

    context "without fees" do
      let(:fees) { [] }

      it { is_expected.to eq({}) }
    end

    context "with a string key" do
      let(:string_result) { integer_result.with(item_key: "1") }
      let(:fees) { [string_result, integer_result] }

      it "keeps the string and integer keys separate" do
        expect(index).to eq({"1" => string_result, 1 => integer_result})
      end
    end

    context "with a nil key" do
      let(:nil_result) { integer_result.with(item_key: nil) }
      let(:fees) { [nil_result] }

      it { is_expected.to eq({nil => nil_result}) }
    end

    context "with fractional and nonfinite floats" do
      let(:fractional_result) { integer_result.with(item_key: 1.5) }
      let(:infinite_result) { integer_result.with(item_key: Float::INFINITY) }
      let(:nan_result) { integer_result.with(item_key: Float::NAN) }
      let(:fees) { [fractional_result, infinite_result, nan_result] }

      it "keeps those keys unchanged" do
        expect(index).to eq({1.5 => fractional_result, Float::INFINITY => infinite_result, Float::NAN => nan_result})
      end
    end
  end

  describe Integrations::Aggregator::Taxes::TaxResult::TaxBreakdownItem do
    describe "#applied_tax_attributes" do
      subject(:attributes) { item.applied_tax_attributes }

      let(:item) { build(:tax_breakdown_item, name: "GST/HST", type:, rate: "0.10", tax_amount: 990) }
      let(:type) { "tax" }

      it "returns the text fields of an applied tax, without the rate" do
        expect(attributes).to eq(tax_description: "tax", tax_code: "gst_hst", tax_name: "GST/HST")
      end

      context "when the provider gives no type" do
        let(:type) { nil }

        it "returns no description" do
          expect(attributes).to eq(tax_description: nil, tax_code: "gst_hst", tax_name: "GST/HST")
        end
      end
    end
  end
end
