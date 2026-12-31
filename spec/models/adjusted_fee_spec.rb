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

  describe "Scopes" do
    let_it_be(:invoice) { create(:invoice) }
    let_it_be(:subscription) { create(:subscription, customer: invoice.customer) }

    let(:from_datetime) { Time.zone.parse("2022-03-01") }
    let(:to_datetime) { Time.zone.parse("2022-03-31").end_of_day }
    let(:attributes) { {invoice:, subscription:, fee: nil} }

    describe ".matching_charge_boundaries" do
      let(:boundaries) do
        BillingPeriodBoundaries.new(
          from_datetime: nil,
          to_datetime: nil,
          charges_from_datetime: from_datetime,
          charges_to_datetime: to_datetime,
          charges_duration: 31,
          timestamp: nil
        )
      end
      let(:properties) { {charges_from_datetime: from_datetime, charges_to_datetime: to_datetime} }
      let(:matching_fee) { create(:adjusted_fee, **attributes, fee_type: :charge, properties:) }

      before do
        matching_fee
        create(:adjusted_fee, **attributes, fee_type: :charge, properties: properties.merge(charges_from_datetime: from_datetime + 1.day))
        create(:adjusted_fee, **attributes, fee_type: :charge, properties: properties.merge(charges_to_datetime: to_datetime - 1.day))
        create(:adjusted_fee, **attributes, fee_type: :fixed_charge, properties:)
      end

      it "returns the charge adjusted fees of the period" do
        expect(described_class.matching_charge_boundaries(boundaries)).to contain_exactly(matching_fee)
      end

      context "when the boundaries have no charge period" do
        let(:boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime:,
            to_datetime:,
            charges_from_datetime: nil,
            charges_to_datetime: nil,
            charges_duration: nil,
            timestamp: nil
          )
        end

        before { create(:adjusted_fee, **attributes, fee_type: :charge, properties: {}) }

        it "does not return an adjusted fee without dates" do
          expect(described_class.matching_charge_boundaries(boundaries)).to be_empty
        end
      end

      context "when the boundaries are in another time zone" do
        let(:boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime: nil,
            to_datetime: nil,
            charges_from_datetime: from_datetime.in_time_zone("America/New_York"),
            charges_to_datetime: to_datetime.in_time_zone("America/New_York"),
            charges_duration: 31,
            timestamp: nil
          )
        end

        it "returns the charge adjusted fees of the same instants" do
          expect(described_class.matching_charge_boundaries(boundaries)).to contain_exactly(matching_fee)
        end
      end

      context "when an adjusted fee ends one hour earlier on the same day" do
        before do
          create(:adjusted_fee, **attributes, fee_type: :charge, properties: properties.merge(charges_to_datetime: to_datetime - 1.hour))
        end

        it "does not return it" do
          expect(described_class.matching_charge_boundaries(boundaries)).to contain_exactly(matching_fee)
        end
      end
    end

    describe ".matching_fixed_charge_boundaries" do
      let(:properties) { {fixed_charges_from_datetime: from_datetime, fixed_charges_to_datetime: to_datetime} }
      let(:matching_fee) { create(:adjusted_fee, **attributes, fee_type: :fixed_charge, properties:) }

      before do
        matching_fee
        create(:adjusted_fee, **attributes, fee_type: :fixed_charge, properties: properties.merge(fixed_charges_from_datetime: from_datetime + 1.day))
        create(:adjusted_fee, **attributes, fee_type: :fixed_charge, properties: properties.merge(fixed_charges_to_datetime: to_datetime - 1.day))
        create(:adjusted_fee, **attributes, fee_type: :charge, properties:)
      end

      it "returns the fixed charge adjusted fees of the period" do
        expect(described_class.matching_fixed_charge_boundaries(from_datetime:, to_datetime:)).to contain_exactly(matching_fee)
      end

      context "when adjusted fees have no dates or only one" do
        before do
          create(:adjusted_fee, **attributes, fee_type: :fixed_charge, properties: {})
          create(:adjusted_fee, **attributes, fee_type: :fixed_charge, properties: properties.except(:fixed_charges_from_datetime))
          create(:adjusted_fee, **attributes, fee_type: :fixed_charge, properties: properties.except(:fixed_charges_to_datetime))
        end

        it "returns nothing without a period" do
          expect(described_class.matching_fixed_charge_boundaries(from_datetime: nil, to_datetime: nil)).to be_empty
        end

        it "returns nothing when only one date is missing" do
          expect(described_class.matching_fixed_charge_boundaries(from_datetime: nil, to_datetime:)).to be_empty
          expect(described_class.matching_fixed_charge_boundaries(from_datetime:, to_datetime: nil)).to be_empty
        end
      end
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
    it "accepts a value of 15 integer digits in EUR" do
      expect(described_class.unit_precise_amount_out_of_range?("#{"9" * 15}.99", currency: "EUR")).to be(false)
    end

    it "refuses a value of 16 integer digits" do
      expect(described_class.unit_precise_amount_out_of_range?("1#{"0" * 15}", currency: "JPY")).to be(true)
      expect(described_class.unit_precise_amount_out_of_range?("-1e15", currency: "JPY")).to be(true)
    end

    it "refuses a huge exponent" do
      expect(described_class.unit_precise_amount_out_of_range?("1e200000000", currency: "EUR")).to be(true)
    end

    it "refuses a value whose cents exceed the bigint maximum in a currency with a subunit of 10000" do
      # 999_999_999_999_999 * 10_000 (CLF subunit) = 9.99e18 > 2**63 - 1 (about 9.22e18)
      expect(described_class.unit_precise_amount_out_of_range?("9" * 15, currency: "CLF")).to be(true)
      expect(described_class.unit_precise_amount_out_of_range?("9" * 14, currency: "CLF")).to be(false)
    end

    it "refuses a value whose fee amount, units times the unit amount, exceeds the bigint maximum" do
      # 100 units * 999_999_999_999_999 * 100 (EUR subunit) = 9.99e18 > 2**63 - 1
      expect(described_class.unit_precise_amount_out_of_range?("9" * 15, currency: "EUR", units: 100)).to be(true)
      expect(described_class.unit_precise_amount_out_of_range?("9" * 15, currency: "EUR", units: 0.5)).to be(false)
      expect(described_class.unit_precise_amount_out_of_range?("9" * 15, currency: "EUR", units: 9)).to be(false)
    end

    it "accepts unparsable input, parsed as zero" do
      expect(described_class.unit_precise_amount_out_of_range?("abc", currency: "EUR")).to be(false)
      expect(described_class.unit_precise_amount_out_of_range?("Infinity", currency: "EUR")).to be(false)
      expect(described_class.unit_precise_amount_out_of_range?(nil, currency: "EUR", units: 100)).to be(false)
    end
  end
end
