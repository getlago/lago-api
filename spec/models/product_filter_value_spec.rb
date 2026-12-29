# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProductFilterValue do
  subject(:product_filter_value) { build(:product_filter_value) }

  it_behaves_like "paper_trail traceable"

  describe "associations" do
    it do
      expect(product_filter_value).to belong_to(:organization)
      expect(product_filter_value).to belong_to(:product_filter)
      expect(product_filter_value).to belong_to(:billable_metric_filter)
    end
  end

  describe "Scopes" do
    describe "default scope" do
      let(:newer) { create(:product_filter_value, created_at: 1.day.ago) }
      let(:older) { create(:product_filter_value, created_at: 2.days.ago) }
      let(:discarded) { create(:product_filter_value, deleted_at: Time.current) }
      let(:ids) { [newer.id, older.id, discarded.id] }

      it "returns kept values ordered by creation date" do
        expect(described_class.where(id: ids)).to eq([older, newer])
        expect(described_class.with_discarded.where(id: ids)).to match_array([older, newer, discarded])
      end
    end
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:value).allow_nil }

    describe "value inclusion in the billable metric filter values" do
      it "is valid when the value belongs to the metric filter values" do
        expect(product_filter_value).to be_valid
      end

      it "is valid without a value (key-only selection selects all configured values)" do
        product_filter_value.value = nil
        expect(product_filter_value).to be_valid
      end

      it "is invalid when the value is not in the metric filter values" do
        product_filter_value.value = "not-a-known-value"
        product_filter_value.valid?
        expect(product_filter_value.errors.added?(:value, :inclusion)).to be(true)
      end
    end

    describe "referenced metric filter must be kept on create" do
      it "rejects a new reference to a discarded metric filter" do
        metric_filter = create(:billable_metric_filter, values: %w[us])
        metric_filter.discard!
        value = build(:product_filter_value, billable_metric_filter: metric_filter, value: "us")
        value.valid?
        expect(value.errors.added?(:billable_metric_filter, :billable_metric_deleted)).to be(true)
      end

      it "rejects a new reference when the metric itself is discarded" do
        metric = create(:billable_metric)
        metric_filter = create(:billable_metric_filter, billable_metric: metric, values: %w[us])
        metric.discard!
        value = build(:product_filter_value, billable_metric_filter: metric_filter, value: "us")
        value.valid?
        expect(value.errors.added?(:billable_metric_filter, :billable_metric_deleted)).to be(true)
      end
    end

    describe "value uniqueness per filter and metric filter" do
      it "rejects the same value twice for the same filter and key" do
        existing = create(:product_filter_value)
        duplicate = build(
          :product_filter_value,
          organization: existing.organization,
          product_filter: existing.product_filter,
          billable_metric_filter: existing.billable_metric_filter,
          value: existing.value
        )
        duplicate.valid?
        expect(duplicate.errors.where(:value, :taken)).to be_present
      end

      it "allows the same value for a different key on the same filter" do
        existing = create(:product_filter_value)
        other_key = create(:billable_metric_filter, organization: existing.organization, values: [existing.value])
        sibling = build(
          :product_filter_value,
          organization: existing.organization,
          product_filter: existing.product_filter,
          billable_metric_filter: other_key,
          value: existing.value
        )
        sibling.valid?
        expect(sibling.errors.where(:value, :taken)).not_to be_present
      end
    end
  end

  describe "#key" do
    it "delegates to the billable metric filter" do
      expect(product_filter_value.key).to eq(product_filter_value.billable_metric_filter.key)
    end
  end
end
