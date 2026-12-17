# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProductFilters::ValidateValuesService do
  subject(:result) { described_class.call(product:, values_params:, product_filter:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:billable_metric, refind: true) { create(:billable_metric, organization:) }
  let_it_be(:region_filter) { create(:billable_metric_filter, organization:, billable_metric:, key: "region", values: %w[us eu]) }
  let_it_be(:scheme_filter) { create(:billable_metric_filter, organization:, billable_metric:, key: "scheme", values: %w[visa mastercard]) }

  let(:product) { create(:product, organization:, billable_metric:) }
  let(:product_filter) { nil }
  let(:values_params) do
    [
      {billable_metric_filter_id: region_filter.id, value: "us"},
      {billable_metric_filter_id: scheme_filter.id, value: "visa"}
    ]
  end

  def create_filter(values, on: product)
    create(:product_filter, organization:, product: on).tap do |filter|
      values.each do |metric_filter, value|
        create(:product_filter_value, organization:, product_filter: filter, billable_metric_filter: metric_filter, value:)
      end
    end
  end

  def count_loaded_filters(&)
    count = 0
    counter = lambda do |*, payload|
      count += payload[:record_count] if %w[ProductFilter ProductFilterValue].include?(payload[:class_name])
    end
    ActiveSupport::Notifications.subscribed(counter, "instantiation.active_record", &)
    count
  end

  it "accepts a value set no other filter uses" do
    create_filter([[region_filter, "eu"], [scheme_filter, "visa"]])

    expect(result).to be_success
  end

  context "when another filter of the product has the same value set" do
    before { create_filter([[region_filter, "us"], [scheme_filter, "visa"]]) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:values]).to eq(["value_already_exist"])
    end

    context "with the values in another order" do
      let(:values_params) do
        [
          {billable_metric_filter_id: scheme_filter.id, value: "visa"},
          {billable_metric_filter_id: region_filter.id, value: "us"}
        ]
      end

      it "returns a validation failure" do
        expect(result.error.messages[:values]).to eq(["value_already_exist"])
      end
    end

    context "when that filter is the one being updated" do
      let(:product_filter) { product.filters.sole }

      it "accepts the value set" do
        expect(result).to be_success
      end
    end
  end

  context "when another filter holds only part of the submitted values" do
    before { create_filter([[region_filter, "us"]]) }

    it "accepts the value set" do
      expect(result).to be_success
    end
  end

  context "when another filter holds the submitted values and more" do
    let(:values_params) { [{billable_metric_filter_id: region_filter.id, value: "us"}] }

    before { create_filter([[region_filter, "us"], [scheme_filter, "visa"]]) }

    it "accepts the value set" do
      expect(result).to be_success
    end
  end

  context "with several values for one key" do
    let(:values_params) do
      [
        {billable_metric_filter_id: region_filter.id, value: "us"},
        {billable_metric_filter_id: region_filter.id, value: "eu"}
      ]
    end

    it "rejects a filter with the same values" do
      create_filter([[region_filter, "eu"], [region_filter, "us"]])

      expect(result.error.messages[:values]).to eq(["value_already_exist"])
    end

    it "accepts a filter with one of them" do
      create_filter([[region_filter, "us"]])

      expect(result).to be_success
    end
  end

  context "with a key-only value" do
    let(:values_params) { [{billable_metric_filter_id: region_filter.id, value: nil}] }

    it "rejects a second key-only filter for the same key" do
      create_filter([[region_filter, nil]])

      expect(result.error.messages[:values]).to eq(["value_already_exist"])
    end

    it "accepts it next to a filter with a value for the key" do
      create_filter([[region_filter, "us"]])

      expect(result).to be_success
    end
  end

  context "when the filter with the same value set is deleted" do
    before { create_filter([[region_filter, "us"], [scheme_filter, "visa"]]).discard! }

    it "accepts the value set" do
      expect(result).to be_success
    end
  end

  context "when a value of another filter is deleted" do
    before do
      filter = create_filter([[region_filter, "us"], [scheme_filter, "visa"]])
      filter.values.find_by(billable_metric_filter: scheme_filter).discard!
    end

    it "compares with the values that remain" do
      expect(result).to be_success

      remaining = described_class.call(product:, values_params: [{billable_metric_filter_id: region_filter.id, value: "us"}])
      expect(remaining.error.messages[:values]).to eq(["value_already_exist"])
    end
  end

  context "when the same value set is on another product" do
    before { create_filter([[region_filter, "us"], [scheme_filter, "visa"]], on: create(:product, organization:, billable_metric:)) }

    it "accepts the value set" do
      expect(result).to be_success
    end
  end

  context "when the product has many filters" do
    before do
      create_filter([[region_filter, "us"], [scheme_filter, "mastercard"]])
      create_filter([[region_filter, "eu"], [scheme_filter, "visa"]])
      create_filter([[region_filter, "eu"], [scheme_filter, "mastercard"]])
    end

    it "checks them without loading them" do
      expect(count_loaded_filters { result }).to eq(0)
      expect(result).to be_success
    end
  end
end
