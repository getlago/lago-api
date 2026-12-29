# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChargeModels::BaseService do
  describe ".apply" do
    let(:aggregation_result) { BillableMetrics::Aggregations::BaseService::Result.new }

    context "when structure is not pricing structure" do
      it "raises an error" do
        expect do
          described_class.apply(pricing_structure: build(:fee), aggregation_result:)
        end.to raise_error(NotImplementedError, "Pricing structure: Fee is not implemented")
      end
    end
  end

  describe "signed catalog tier carryover" do
    subject(:pricing_result) do
      model_class.apply(pricing_structure:, aggregation_result:)
    end

    let(:catalog) { true }
    let(:opening_units) { BigDecimal("-5") }
    let(:flat_amount) { "0" }
    let(:aggregation_result) do
      BillableMetrics::Aggregations::BaseService::Result.new.tap do |aggregation|
        aggregation.aggregation = BigDecimal("10")
        aggregation.carryover_units = opening_units
      end
    end
    let(:pricing_structure) do
      ChargeModels::PricingStructure.new(
        charge_model: model, properties: {ranges_key => ranges}, prorated: false,
        accepts_target_wallet: false, currency: Money::Currency.new("USD"), product_catalog: catalog
      )
    end
    let(:ranges_key) { "#{model}_ranges" }
    let(:ranges) do
      [
        {:from_value => 0, :to_value => 10, price_key => first_price, :flat_amount => flat_amount},
        {:from_value => 11, :to_value => nil, price_key => second_price, :flat_amount => "0"}
      ]
    end

    {
      graduated: [ChargeModels::GraduatedService, "per_unit_amount", "2", "1", "10", "20", "15"],
      graduated_percentage: [ChargeModels::GraduatedPercentageService, "rate", "20", "10", "1", "2", "1.5"],
      volume: [ChargeModels::VolumeService, "per_unit_amount", "2", "1", "10", "20", "10"]
    }.each do |model, (model_class, price_key, first_price, second_price, net_amount, local_amount, positive_amount)|
      context "with #{model}" do
        let(:model) { model }
        let(:model_class) { model_class }
        let(:price_key) { price_key }
        let(:first_price) { first_price }
        let(:second_price) { second_price }

        it "offsets the opening debt without changing the signed aggregation history" do
          expect(pricing_result.units).to eq(5) # -5 opening units + 10 local units.
          expect(pricing_result.amount).to eq(BigDecimal(net_amount))
          expect(aggregation_result).to have_attributes(aggregation: 10, carryover_units: -5)
        end

        context "when the remaining balance is negative and a flat fee is configured" do
          let(:opening_units) { BigDecimal("-20") }
          let(:flat_amount) { "30" }

          it "keeps the signed pricing quantity so fee normalization waives even a positive raw amount" do
            expect(pricing_result.units).to eq(-10) # -20 opening units + 10 local units.
            amount = Fees::AmountsService.call(
              currency: pricing_structure.currency, charge_model_result: pricing_result
            ).amount
            expect(amount.amount_cents).to eq(0)
            expect(aggregation_result).to have_attributes(aggregation: 10, carryover_units: -20)
          end
        end

        context "when the opening debt is exactly consumed" do
          let(:opening_units) { BigDecimal("-10") }
          let(:flat_amount) { "3" }

          it "preserves the first-tier flat fee at exactly zero as v1 does" do
            expect(pricing_result.units).to eq(0)
            expect(pricing_result.amount).to eq(3)
          end
        end

        context "with positive opening units" do
          let(:opening_units) { BigDecimal("5") }

          it "uses the opening units only to select tiers and still bills all local units" do
            expect(pricing_result.units).to eq(10)
            expect(pricing_result.amount).to eq(BigDecimal(positive_amount))
          end
        end

        context "with subscription pricing" do
          let(:catalog) { false }

          it "ignores contract carryover and prices only the supplied charge aggregation" do
            expect(pricing_result.units).to eq(10)
            expect(pricing_result.amount).to eq(BigDecimal(local_amount))
          end
        end
      end
    end
  end
end
