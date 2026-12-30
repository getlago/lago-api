# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::ParseAmountService do
  subject(:result) { described_class.call(amount:, currency:, field:, allow_zero:) }

  let(:amount) { "100.50" }
  let(:currency) { "USD" }
  let(:field) { :credit_amount }
  let(:allow_zero) { false }

  shared_examples "an accepted amount" do |expected_cents|
    it "returns the amount in cents" do
      expect(result).to be_success
      expect(result.amount_cents).to eq(expected_cents)
      expect(result.amount_cents).to be_an(Integer)
    end
  end

  shared_examples "a refused amount" do |error_code|
    it "fails with #{error_code} on the field" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(credit_amount: [error_code])
      expect(result.amount_cents).to be_nil
    end
  end

  shared_examples "a refusal before any conversion" do
    it "refuses before building the currency" do
      allow(Money::Currency).to receive(:new).and_call_original

      result

      expect(Money::Currency).not_to have_received(:new)
    end
  end

  context "with a USD amount" do
    it_behaves_like "an accepted amount", 10_050

    context "with one fractional digit" do
      let(:amount) { "100.5" }

      it_behaves_like "an accepted amount", 10_050
    end

    context "with trailing zeros past the currency precision" do
      let(:amount) { "100.500" }

      it_behaves_like "an accepted amount", 10_050
    end

    context "with a long run of trailing zeros" do
      let(:amount) { "1.000000000000000000000" }

      it_behaves_like "an accepted amount", 100
    end

    context "with no fractional part" do
      let(:amount) { "100" }

      it_behaves_like "an accepted amount", 10_000
    end

    context "with leading zeros past 19 integer digits" do
      let(:amount) { "0000000000000000000001.50" }

      it_behaves_like "an accepted amount", 150
    end

    context "with the smallest unit" do
      let(:amount) { "0.01" }

      it_behaves_like "an accepted amount", 1
    end

    context "with a value finer than the currency" do
      let(:amount) { "100.501" }

      it_behaves_like "a refused amount", "value_is_invalid"
    end

    context "with zero" do
      let(:amount) { "0" }

      it_behaves_like "a refused amount", "value_is_invalid"
    end

    context "with zero written with decimals" do
      let(:amount) { "0.00" }

      it_behaves_like "a refused amount", "value_is_invalid"
    end

    context "with zero allowed" do
      let(:allow_zero) { true }
      let(:amount) { "0" }

      it_behaves_like "an accepted amount", 0

      context "with zero written with decimals" do
        let(:amount) { "0.00" }

        it_behaves_like "an accepted amount", 0
      end
    end

    context "with a value one cent past the bigint range" do
      let(:amount) { "92233720368547758.08" }

      it_behaves_like "a refused amount", "value_is_invalid"
    end

    context "with the largest bigint in cents" do
      let(:amount) { "92233720368547758.07" }

      it_behaves_like "an accepted amount", 9_223_372_036_854_775_807
    end
  end

  context "with a JPY amount" do
    let(:currency) { "JPY" }
    let(:amount) { "1500" }

    it_behaves_like "an accepted amount", 1500

    context "with a zero fraction" do
      let(:amount) { "1.0" }

      it_behaves_like "an accepted amount", 1
    end

    context "with a fraction past the integer part" do
      let(:amount) { "1.00000000000000000000" }

      it_behaves_like "an accepted amount", 1
    end

    context "with a value finer than the currency" do
      let(:amount) { "1.5" }

      it_behaves_like "a refused amount", "value_is_invalid"
    end

    context "with the largest bigint in a 19-digit integer part" do
      let(:amount) { "9223372036854775807" }

      it_behaves_like "an accepted amount", 9_223_372_036_854_775_807
    end

    context "with one past the largest bigint" do
      let(:amount) { "9223372036854775808" }

      it_behaves_like "a refused amount", "value_is_invalid"
    end
  end

  context "with a KWD amount" do
    let(:currency) { "KWD" }
    let(:amount) { "1.234" }

    it_behaves_like "an accepted amount", 1234
  end

  context "with an integer part longer than 19 digits" do
    let(:amount) { "1" * 30 }

    it_behaves_like "a refused amount", "value_is_invalid"

    context "with a fractional part" do
      let(:amount) { "12345678901234567890.5" }

      it_behaves_like "a refused amount", "value_is_invalid"
    end
  end

  context "with a valid amount longer than 64 characters" do
    let(:amount) { "0" * 64 + "1" } # 65 characters, otherwise one cent

    it_behaves_like "a refused amount", "value_is_invalid"
    it_behaves_like "a refusal before any conversion"
  end

  context "with a valid amount of 64 characters" do
    let(:amount) { "0" * 63 + "1" }

    it_behaves_like "an accepted amount", 100
  end

  context "with a nil amount" do
    let(:amount) { nil }

    it_behaves_like "a refused amount", "value_is_mandatory"
  end

  {
    "a JSON integer" => 100,
    "a JSON float" => 100.5,
    "a boolean" => true,
    "an array" => ["100"],
    "a hash" => {"value" => "100"},
    "an empty string" => "",
    "a leading space" => " 1",
    "a trailing newline" => "1\n",
    "a plus sign" => "+1",
    "a minus sign" => "-1",
    "an exponent" => "1e2",
    "a trailing dot" => "1.",
    "a leading dot" => ".5",
    "a comma separator" => "1,5",
    "an underscore separator" => "1_000",
    "non-ASCII digits" => "١٢"
  }.each do |description, malformed|
    context "with #{description}" do
      let(:amount) { malformed }

      it_behaves_like "a refused amount", "value_is_invalid"
      it_behaves_like "a refusal before any conversion"
    end
  end

  context "with another field" do
    let(:field) { :threshold_credits }
    let(:amount) { "0" }

    it "names the given field" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(threshold_credits: ["value_is_invalid"])
    end

    context "with a nil amount" do
      let(:amount) { nil }

      it "names the given field" do
        expect(result.error.messages).to eq(threshold_credits: ["value_is_mandatory"])
      end
    end
  end
end
