# frozen_string_literal: true

require "rails_helper"

RSpec.describe Events::BillingPeriodFilters::FilterIndex do
  subject(:filter_index) { described_class.new(target_filter) }

  let(:organization) { create(:organization) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:charge) { create(:standard_charge, organization:, billable_metric:) }
  let(:target_filter) { Events::BillingPeriodFilters::FilterTarget.from_charge(charge:) }
  let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us asia]) }
  let(:size) { create(:billable_metric_filter, billable_metric:, key: "size", values: %w[512 1024]) }

  let(:eu_filter) { create_filter(4.days.ago, region => ["eu"]) }
  let(:eu_small_filter) { create_filter(3.days.ago, region => ["eu"], size => ["512"]) }
  let(:small_filter) { create_filter(2.days.ago, size => ["512"]) }
  let(:all_regions_filter) { create_filter(1.day.ago, region => [ChargeFilterValue::ALL_FILTER_VALUES]) }

  def create_filter(updated_at, values_by_metric_filter)
    create(:charge_filter, charge:, updated_at:).tap do |filter|
      values_by_metric_filter.each do |billable_metric_filter, values|
        create(:charge_filter_value, charge_filter: filter, billable_metric_filter:, values:)
      end
    end
  end

  before { [eu_filter, eu_small_filter, small_filter, all_regions_filter] }

  describe "#matching_filters" do
    it "returns the filters allowing every property of the event, in the order of the filters" do
      expect(filter_index.matching_filters({"region" => "eu", "size" => "512"}))
        .to eq([eu_filter, eu_small_filter, small_filter, all_regions_filter])
      expect(filter_index.matching_filters({"region" => "eu", "size" => "1024"})).to eq([eu_filter, all_regions_filter])
      expect(filter_index.matching_filters({"region" => "us"})).to eq([all_regions_filter])
    end

    it "compares the event properties as strings" do
      expect(filter_index.matching_filters({"size" => 512})).to eq([small_filter])
    end

    it "does not match a filter on a key the event lacks" do
      expect(filter_index.matching_filters({"size" => "1024"})).to eq([])
      expect(filter_index.matching_filters({})).to eq([])
    end

    it "agrees with EventMatchingService on every combination of properties" do
      combinations = [nil, "eu", "us", "mars"].product([nil, "512", "1024"]).map do |region_value, size_value|
        {"region" => region_value, "size" => size_value, "other" => "x"}.compact
      end

      combinations.each do |properties|
        event = Event.new(code: billable_metric.code, properties:)
        expected = Events::BillingPeriodFilters::EventMatchingService.call(target_filter:, event:).matching_filters

        expect(filter_index.matching_filters(properties)).to eq(expected)
      end
    end
  end

  describe "#overlapping_filters" do
    it "returns the filters allowing a selected value on each key they share, in the order of the filters" do
      expect(filter_index.overlapping_filters({"region" => ["eu"]}))
        .to eq([eu_filter, eu_small_filter, small_filter, all_regions_filter])
      expect(filter_index.overlapping_filters({"region" => ["us"], "size" => ["1024"]})).to eq([all_regions_filter])
      expect(filter_index.overlapping_filters({"size" => ["1024"]})).to eq([eu_filter, all_regions_filter])
    end

    it "returns every filter for a selection without keys" do
      expect(filter_index.overlapping_filters({})).to eq([eu_filter, eu_small_filter, small_filter, all_regions_filter])
    end
  end
end
