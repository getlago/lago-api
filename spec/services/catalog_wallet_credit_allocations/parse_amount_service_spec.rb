# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocations::ParseAmountService do
  subject(:result) { described_class.call(amount:, currency:, field: :credit_amount, allow_zero:) }

  let(:amount) { "100" }
  let(:currency) { "USD" }
  let(:allow_zero) { false }

  shared_examples "a refused amount" do |error_code|
    it "fails on the given field with #{error_code}" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(credit_amount: [error_code])
      expect(result.amount_cents).to be_nil
    end
  end

  it "converts the major units into cents" do
    expect(result).to be_success
    expect(result.amount_cents).to eq(10_000)
  end

  context "with a fraction" do
    let(:amount) { "100.5" }

    it "converts it at the currency precision" do
      expect(result.amount_cents).to eq(10_050)
    end
  end

  context "with a fraction at the KWD precision" do
    let(:amount) { "1.005" }
    let(:currency) { "KWD" }

    it "keeps the three decimals" do
      expect(result).to be_success
      expect(result.amount_cents).to eq(1005)
    end
  end

  context "with a zero fraction finer than JPY" do
    let(:amount) { "1.0" }
    let(:currency) { "JPY" }

    it "accepts the integral value" do
      expect(result).to be_success
      expect(result.amount_cents).to eq(1)
    end
  end

  context "with the bigint maximum" do
    let(:amount) { "92233720368547758.07" }

    it "accepts it" do
      expect(result).to be_success
      expect(result.amount_cents).to eq(9_223_372_036_854_775_807)
    end
  end

  context "with zero allowed" do
    let(:allow_zero) { true }

    context "with 0" do
      let(:amount) { "0" }

      it "returns zero cents" do
        expect(result).to be_success
        expect(result.amount_cents).to eq(0)
      end
    end

    context "with 0.00" do
      let(:amount) { "0.00" }

      it "returns zero cents" do
        expect(result).to be_success
        expect(result.amount_cents).to eq(0)
      end
    end
  end

  context "with 0" do
    let(:amount) { "0" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with 0.00" do
    let(:amount) { "0.00" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a nil amount" do
    let(:amount) { nil }

    it_behaves_like "a refused amount", "value_is_mandatory"
  end

  context "with a fraction finer than USD" do
    let(:amount) { "100.005" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a fraction on JPY" do
    let(:amount) { "1.5" }
    let(:currency) { "JPY" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a negative amount" do
    let(:amount) { "-1" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with an exponent" do
    let(:amount) { "1e2" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a leading space" do
    let(:amount) { " 100" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with an empty string" do
    let(:amount) { "" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a trailing dot" do
    let(:amount) { "100." }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with an Integer" do
    let(:amount) { 100 }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a Float" do
    let(:amount) { 100.5 }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a Hash" do
    let(:amount) { {value: "100"} }

    it_behaves_like "a refused amount", "value_is_invalid"
  end

  context "with a value above bigint" do
    let(:amount) { "92233720368547758.08" }

    it_behaves_like "a refused amount", "value_is_invalid"
  end
end
