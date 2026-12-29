# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::Reports::ProductDimensionKey do
  subject(:dimension_key) { described_class.build(organization:, matched_filter_ids:) }

  let(:organization) { create(:organization) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:product) { create(:product, organization:, billable_metric:) }
  let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
  let(:tier) { create(:billable_metric_filter, billable_metric:, key: "tier", values: %w[gold silver]) }

  let(:region_eu) { create_filter({region => ["eu"]}) }
  let(:region_eu_gold) { create_filter({region => ["eu"], tier => ["gold"]}) }
  let(:every_region) { create_filter({region => [nil]}) }
  let(:matched_filter_ids) { [set(region_eu), set(region_eu, region_eu_gold), set(every_region)] }

  def create_filter(values_by_metric_filter, created_at: Time.current)
    create(:product_filter, organization:, product:, created_at:).tap do |product_filter|
      values_by_metric_filter.each do |metric_filter, values|
        values.each { create(:product_filter_value, organization:, product_filter:, billable_metric_filter: metric_filter, value: it) }
      end
    end
  end

  def set(*filters)
    filters.map(&:id).sort.join(",")
  end

  it "keys every matched set on the values of its winner, by the static precedence" do
    all_values = ChargeFilterValue::ALL_FILTER_VALUES
    sets = [set(region_eu), set(region_eu, region_eu_gold), set(every_region)].map { "'#{it}'" }.join(", ")

    values = ['{"region":["eu"]}', '{"region":["eu"],"tier":["gold"]}', "{\"region\":[\"#{all_values}\"]}"]

    expect(dimension_key.sql).to eq(
      "concat(transform(matched_filter_ids, [#{sets}], [#{values.map { "'#{it}'" }.join(", ")}], ''), " \
        "char(31), if(grouped_by IN ('', '{}'), '', grouped_by))"
    )
  end

  it "names a filter on every value of a key after the key, as for a charge filter" do
    key = %({"region":["#{ChargeFilterValue::ALL_FILTER_VALUES}"]}#{described_class::SEPARATOR})

    expect(dimension_key.dimension(key).name).to eq("region")
  end

  context "with a filter on every value next to a narrower one" do
    let(:matched_filter_ids) { [set(region_eu, every_region)] }

    it "lets the narrower one win, as billing does without priced filters" do
      expect(dimension_key.sql).to include(%(['#{set(region_eu, every_region)}'], ['{"region":["eu"]}']))
    end
  end

  context "with two filters of the same shape" do
    let(:older) { create_filter({region => ["us"]}, created_at: 2.days.ago) }
    let(:matched_filter_ids) { [set(region_eu, older)] }

    it "lets the oldest win" do
      expect(dimension_key.sql).to include(%(['#{set(region_eu, older)}'], ['{"region":["us"]}']))
    end
  end

  context "without a matched filter" do
    let(:matched_filter_ids) { [] }

    it "gives every row the no-filter dimension" do
      expect(dimension_key.sql).to start_with("concat('', char(31)")
    end
  end

  context "with a deleted filter" do
    let(:matched_filter_ids) { [set(region_eu_gold)] }

    before do
      region_eu_gold
      travel_to(1.day.from_now) { ProductFilters::DestroyService.call!(product_filter: region_eu_gold) }
    end

    it "keeps the values it had when it was deleted" do
      expect(dimension_key.sql).to include(%(['#{set(region_eu_gold)}'], ['{"region":["eu"],"tier":["gold"]}']))
    end
  end

  context "with a kept filter whose values were replaced" do
    let(:matched_filter_ids) { [set(region_eu)] }
    let(:params) { {values: [{billable_metric_filter_id: region.id, value: "us"}]} }

    before do
      region_eu
      # Time stands still, so the update discards the old values at the instant it creates the new ones.
      travel_to(1.day.from_now) { ProductFilters::UpdateService.call!(product_filter: region_eu, params:) }
    end

    it "keys it on its new values only" do
      expect(dimension_key.sql).to include(%(['#{set(region_eu)}'], ['{"region":["us"]}']))
    end
  end

  context "with a deleted filter whose values were replaced while it was used" do
    let(:matched_filter_ids) { [set(region_eu)] }

    before do
      region_eu
      travel_to(1.day.from_now) do
        region_eu.values.discard_all!
        create(:product_filter_value, organization:, product_filter: region_eu, billable_metric_filter: region, value: "us")
      end
      travel_to(2.days.from_now) { ProductFilters::DestroyService.call!(product_filter: region_eu) }
    end

    it "keys it on the values it had when it was deleted" do
      expect(dimension_key.sql).to include(%(['#{set(region_eu)}'], ['{"region":["us"]}']))
    end
  end

  context "with another organization's filter" do
    subject(:dimension_key) { described_class.build(organization: create(:organization), matched_filter_ids:) }

    it "ignores it" do
      expect(dimension_key.sql).to start_with("concat('', char(31)")
    end
  end
end
