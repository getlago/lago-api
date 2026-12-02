# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletSelectors::ValidateScopeService do
  subject(:result) { described_class.call(scope:) }

  let(:scope) do
    [
      {type: "contract", product_code: "api_calls", with_product_filters: true},
      {type: "contract", product_code: "llm", product_filter_codes: %w[eu us]},
      {type: "contract", fee_types: %w[metered fixed]}
    ]
  end

  def entry(index, selector_type, fee_type: nil, product_code: nil, product_filter_code: nil, with_product_filters: false)
    described_class::Entry.new(index:, selector_type:, fee_type:, product_code:, product_filter_code:, with_product_filters:)
  end

  it "returns one entry per target, with the index of its scope entry" do
    expect(result).to be_success
    expect(result.entries).to eq(
      [
        entry(0, "product", product_code: "api_calls", with_product_filters: true),
        entry(1, "product_filters", product_code: "llm", product_filter_code: "eu"),
        entry(1, "product_filters", product_code: "llm", product_filter_code: "us"),
        entry(2, "fee_type", fee_type: "metered"),
        entry(2, "fee_type", fee_type: "fixed")
      ]
    )
  end

  context "with string keys" do
    let(:scope) do
      [
        {"type" => "contract", "product_code" => "api_calls", "with_product_filters" => true},
        {"type" => "contract", "product_code" => "llm", "product_filter_codes" => ["eu"]},
        {"type" => "contract", "fee_types" => ["fixed"]}
      ]
    end

    it "reads them" do
      expect(result.entries).to eq(
        [
          entry(0, "product", product_code: "api_calls", with_product_filters: true),
          entry(1, "product_filters", product_code: "llm", product_filter_code: "eu"),
          entry(2, "fee_type", fee_type: "fixed")
        ]
      )
    end
  end

  context "without with_product_filters" do
    let(:scope) { [{type: "contract", product_code: "api_calls"}] }

    it "reads the flag as false" do
      expect(result.entries).to eq([entry(0, "product", product_code: "api_calls")])
    end
  end

  context "with with_product_filters false" do
    let(:scope) { [{type: "contract", product_code: "api_calls", with_product_filters: false}] }

    it "reads the flag as false" do
      expect(result.entries).to eq([entry(0, "product", product_code: "api_calls")])
    end
  end

  context "with null with_product_filters" do
    let(:scope) { [{type: "contract", product_code: "api_calls", with_product_filters: nil}] }

    it "reads the flag as false" do
      expect(result.entries).to eq([entry(0, "product", product_code: "api_calls")])
    end
  end

  context "with null with_product_filters next to filter codes" do
    let(:scope) { [{type: "contract", product_code: "llm", product_filter_codes: ["eu"], with_product_filters: nil}] }

    it "reads a product filters entry" do
      expect(result.entries).to eq([entry(0, "product_filters", product_code: "llm", product_filter_code: "eu")])
    end
  end

  context "with null product filter codes" do
    let(:scope) { [{type: "contract", product_code: "api_calls", product_filter_codes: nil}] }

    it "reads a product entry" do
      expect(result.entries).to eq([entry(0, "product", product_code: "api_calls")])
    end
  end

  context "with null fee types on a product entry" do
    let(:scope) { [{type: "contract", product_code: "api_calls", fee_types: nil}] }

    it "reads a product entry" do
      expect(result.entries).to eq([entry(0, "product", product_code: "api_calls")])
    end
  end

  context "with a null product code on a fee types entry" do
    let(:scope) { [{type: "contract", fee_types: ["fixed"], product_code: nil}] }

    it "reads a fee type entry" do
      expect(result.entries).to eq([entry(0, "fee_type", fee_type: "fixed")])
    end
  end

  context "with duplicates inside one entry" do
    let(:scope) do
      [
        {type: "contract", product_code: "llm", product_filter_codes: %w[eu eu]},
        {type: "contract", fee_types: %w[metered metered]}
      ]
    end

    it "returns one entry per distinct code" do
      expect(result.entries).to eq(
        [
          entry(0, "product_filters", product_code: "llm", product_filter_code: "eu"),
          entry(1, "fee_type", fee_type: "metered")
        ]
      )
    end
  end

  context "with the same target in two entries" do
    let(:scope) do
      [
        {type: "contract", product_code: "api_calls"},
        {type: "contract", product_code: "api_calls", with_product_filters: true}
      ]
    end

    it "keeps both entries" do
      expect(result.entries).to eq(
        [
          entry(0, "product", product_code: "api_calls"),
          entry(1, "product", product_code: "api_calls", with_product_filters: true)
        ]
      )
    end
  end

  context "with an empty scope" do
    let(:scope) { [] }

    it "returns no entry" do
      expect(result).to be_success
      expect(result.entries).to eq([])
    end
  end

  [{type: "contract", fee_types: ["metered"]}, "metered", nil].each do |value|
    context "with scope #{value.inspect}" do
      let(:scope) { value }

      it "returns value_is_invalid on the list" do
        expect(result).to be_failure
        expect(result.error.messages).to eq({scope: ["value_is_invalid"]})
      end
    end
  end

  context "with an entry that is not an object" do
    let(:scope) { ["metered", {type: "contract", fee_types: ["metered"]}] }

    it "returns value_is_invalid on the entry" do
      expect(result).to be_failure
      expect(result.error.messages).to eq({"scope[0]": ["value_is_invalid"]})
    end
  end

  describe "refused entries" do
    [
      ["a type other than contract", {type: "plan", fee_types: ["metered"]}, :type, "value_is_invalid", {allowed_values: ["contract"]}],
      ["no type", {fee_types: ["metered"]}, :type, "value_is_invalid", {allowed_values: ["contract"]}],
      ["an unknown field", {type: "contract", product_code: "api_calls", region: "eu"}, :region, "value_is_invalid"],
      ["filter codes with with_product_filters true", {type: "contract", product_code: "llm", product_filter_codes: ["eu"], with_product_filters: true}, :with_product_filters, "value_is_invalid"],
      ["filter codes with with_product_filters false", {type: "contract", product_code: "llm", product_filter_codes: ["eu"], with_product_filters: false}, :with_product_filters, "value_is_invalid"],
      ["a non boolean with_product_filters", {type: "contract", product_code: "api_calls", with_product_filters: "yes"}, :with_product_filters, "value_is_invalid"],
      ["filter codes without a product", {type: "contract", product_filter_codes: ["eu"]}, :product_code, "value_is_mandatory"],
      ["with_product_filters without a product", {type: "contract", with_product_filters: true}, :product_code, "value_is_mandatory"],
      ["no target", {type: "contract"}, :product_code, "value_is_mandatory"],
      ["a product code that is not a string", {type: "contract", product_code: 123}, :product_code, "value_is_invalid"],
      ["fee types with a product", {type: "contract", fee_types: ["metered"], product_code: "api_calls"}, :fee_types, "value_is_invalid"],
      ["fee types with filter codes", {type: "contract", fee_types: ["metered"], product_filter_codes: ["eu"]}, :fee_types, "value_is_invalid"],
      ["fee types with with_product_filters", {type: "contract", fee_types: ["metered"], with_product_filters: false}, :fee_types, "value_is_invalid"],
      ["empty filter codes", {type: "contract", product_code: "llm", product_filter_codes: []}, :product_filter_codes, "value_is_invalid"],
      ["a blank filter code", {type: "contract", product_code: "llm", product_filter_codes: [""]}, :product_filter_codes, "value_is_invalid"],
      ["a filter code that is not a string", {type: "contract", product_code: "llm", product_filter_codes: [1]}, :product_filter_codes, "value_is_invalid"],
      ["filter codes that are not a list", {type: "contract", product_code: "llm", product_filter_codes: "eu"}, :product_filter_codes, "value_is_invalid"],
      ["filter codes false", {type: "contract", product_code: "llm", product_filter_codes: false}, :product_filter_codes, "value_is_invalid"],
      ["empty fee types", {type: "contract", fee_types: []}, :fee_types, "value_is_invalid"],
      ["fee types that are not a list", {type: "contract", fee_types: "metered"}, :fee_types, "value_is_invalid"],
      ["an unknown fee type", {type: "contract", fee_types: %w[metered usage]}, :fee_types, "value_is_invalid", {allowed_values: %w[fixed metered]}],
      ["a null fee type", {type: "contract", fee_types: [nil]}, :fee_types, "value_is_invalid", {allowed_values: %w[fixed metered]}]
    ].each do |description, refused_entry, field, error_code, meta|
      context "with #{description}" do
        let(:scope) { [{type: "contract", fee_types: ["metered"]}, refused_entry] }

        it "returns #{error_code} on that entry's #{field}" do
          expect(result).to be_failure
          expect(result.error.messages).to eq({"scope[1].#{field}": [error_code]})
          expect(result.error.meta).to eq({"scope[1].#{field}": meta}.compact)
        end
      end
    end
  end
end
