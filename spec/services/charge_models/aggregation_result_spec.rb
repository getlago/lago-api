# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChargeModels::AggregationResult do
  [
    Charges::CalculatePriceService::AggregationResult,
    Fees::ProjectionService::UnitsAggregationResult,
    FixedChargeEvents::Aggregations::BaseService::Result
  ].each do |result_class|
    context "with #{result_class}" do
      subject(:aggregation_result) do
        result_class.new.tap { |result| result.aggregation = aggregation_units }
      end

      [10, 0].each do |units|
        context "with #{units} aggregated units" do
          let(:aggregation_units) { units }

          it "uses the aggregation and has no closing or carryover units" do
            expect(aggregation_result).to have_attributes(
              billable_units: aggregation_units,
              closing_units: nil,
              carryover_units: nil
            )
          end
        end
      end
    end
  end

  context "with BillableMetrics::Aggregations::BaseService::Result" do
    subject(:aggregation_result) do
      BillableMetrics::Aggregations::BaseService::Result.new.tap do |result|
        result.aggregation = 10
        result.closing_units = closing_units
        result.carryover_units = 3
      end
    end

    let(:closing_units) { nil }

    it "uses the aggregation when there is no closing value" do
      expect(aggregation_result).to have_attributes(billable_units: 10, closing_units: nil, carryover_units: 3)
    end

    context "with a positive closing value" do
      let(:closing_units) { 7 }

      it "uses the closing units and preserves the carryover units" do
        expect(aggregation_result).to have_attributes(billable_units: 7, closing_units: 7, carryover_units: 3)
      end
    end

    context "with a zero closing value" do
      let(:closing_units) { 0 }

      it "uses zero instead of falling back to the aggregation" do
        expect(aggregation_result).to have_attributes(billable_units: 0, closing_units: 0, carryover_units: 3)
      end
    end
  end
end
