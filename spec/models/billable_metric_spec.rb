# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillableMetric do
  subject(:billable_metric) { create_default(:billable_metric) }

  let_it_be(:organization) { create_default(:organization) }

  it_behaves_like "paper_trail traceable"

  describe "associations" do
    it do
      expect(subject).to belong_to(:organization)

      expect(subject).to have_many(:alerts).class_name("UsageMonitoring::Alert")
      expect(subject).to have_many(:charges).dependent(:destroy)
      expect(subject).to have_many(:plans).through(:charges)
      expect(subject).to have_many(:fees).through(:charges)
      expect(subject).to have_many(:subscriptions).through(:plans)
      expect(subject).to have_many(:invoices).through(:fees)
      expect(subject).to have_many(:coupon_targets)
      expect(subject).to have_many(:coupons).through(:coupon_targets)
      expect(subject).to have_many(:groups).dependent(:delete_all)
      expect(subject).to have_many(:filters).order(:key).dependent(:delete_all).class_name("BillableMetricFilter")
      expect(subject).to have_many(:product_filter_values).through(:filters)
      expect(subject).to have_many(:netsuite_mappings).dependent(:destroy)
    end
  end

  describe "Clickhouse associations", clickhouse: true do
    it do
      expect(subject).to have_many(:activity_logs).class_name("Clickhouse::ActivityLog").order(logged_at: :desc)
      expect(described_class.reflect_on_association(:activity_logs).options).to include(as: :resource)
    end
  end

  describe "Scopes" do
    describe ".with_expression" do
      it "returns the metrics with an expression" do
        with_expression = create(:billable_metric, expression: "1 + event.timestamp")
        create(:billable_metric, expression: "")
        create(:billable_metric, expression: nil)

        expect(described_class.with_expression).to eq([with_expression])
      end
    end
  end

  describe "soft deletion" do
    it "hides discarded metrics behind the default scope" do
      discarded = create(:billable_metric, :discarded)

      expect(described_class.discard_column).to eq(:deleted_at)
      expect(described_class.all).not_to include(discarded)
      expect(described_class.with_discarded).to include(discarded)
    end
  end

  it { validate_presence_of(:field_name) }
  it { validate_presence_of(:custom_aggregator) }

  describe "#aggregation_type=" do
    let(:billable_metric) { described_class.new }

    it "assigns the aggregation type" do
      billable_metric.aggregation_type = :count_agg
      billable_metric.valid?

      expect(billable_metric).to be_count_agg
      expect(billable_metric.errors[:aggregation_type]).to be_blank
    end

    context "when aggregation type is invalid" do
      it "does not assign the aggregation type" do
        billable_metric.aggregation_type = :invalid_agg
        billable_metric.valid?

        expect(billable_metric.aggregation_type).to be_nil
        expect(billable_metric.errors[:aggregation_type]).to include("value_is_invalid")
      end
    end
  end

  describe "#reset_field_name_for_count_agg" do
    it "clears the field_name when the aggregation type is count_agg" do
      billable_metric = build(:billable_metric, aggregation_type: :count_agg, field_name: "custom_field")

      expect(billable_metric).to be_valid
      expect(billable_metric.field_name).to be_nil
    end

    it "drops a stale field_name when switching an existing metric to count_agg" do
      billable_metric = create(:sum_billable_metric, field_name: "custom_field")

      billable_metric.update!(aggregation_type: :count_agg)

      expect(billable_metric.reload.field_name).to be_nil
    end

    it "keeps the field_name for aggregation types that use it" do
      billable_metric = build(:sum_billable_metric, field_name: "custom_field")

      expect(billable_metric).to be_valid
      expect(billable_metric.field_name).to eq("custom_field")
    end
  end

  describe "#validate_recurring" do
    let(:recurring) { false }
    let(:billable_metric) { build(:max_billable_metric, recurring:) }

    it "does not return an error if recurring is false for max_agg" do
      expect(billable_metric).to be_valid
    end

    context "when recurring is true" do
      let(:recurring) { true }

      it "returns an error for max_agg" do
        expect(billable_metric).not_to be_valid
        expect(billable_metric.errors.messages[:recurring]).to include("not_compatible_with_aggregation_type")
      end
    end

    context "when recurring is true and aggregation type is latest_agg" do
      let(:billable_metric) { build(:latest_billable_metric, recurring:) }
      let(:recurring) { true }

      it "returns an error" do
        expect(billable_metric).not_to be_valid
        expect(billable_metric.errors.messages[:recurring]).to include("not_compatible_with_aggregation_type")
      end
    end
  end

  describe "#validate_expression" do
    let(:expression) { "" }
    let(:billable_metric) { build(:max_billable_metric, expression:) }

    it "does not return an error if expression is blank" do
      expect(billable_metric).to be_valid
    end

    context "with valid expression" do
      let(:expression) { "1 + event.timestamp" }

      it "does not return an error" do
        expect(billable_metric).to be_valid
      end
    end

    context "when expression is not valid" do
      let(:expression) { "1+" }

      it "returns an error for expression" do
        expect(billable_metric).not_to be_valid
        expect(billable_metric.errors.messages[:expression]).to include("invalid_expression")
      end
    end
  end

  describe "#recurring_balance?" do
    let(:billable_metric) { build(:billable_metric, organization:, aggregation_type:, recurring:) }
    let(:recurring) { true }

    {
      count_agg: false,
      sum_agg: true,
      max_agg: false,
      unique_count_agg: true,
      weighted_sum_agg: true,
      latest_agg: false,
      custom_agg: false
    }.each do |aggregation, supports_balance|
      context "with #{aggregation}" do
        let(:aggregation_type) { aggregation }

        it "classifies the recurring balance without changing the recurring flag" do
          expect(billable_metric.recurring_balance?).to be(supports_balance)
          expect(billable_metric.recurring?).to be(true)
        end

        context "when not recurring" do
          let(:recurring) { false }

          it "does not have a recurring balance" do
            expect(billable_metric.recurring_balance?).to be(false)
            expect(billable_metric.recurring?).to be(false)
          end
        end
      end
    end
  end

  describe "#payable_in_advance?" do
    it do
      described_class::AGGREGATION_TYPES_PAYABLE_IN_ADVANCE.each do |agg|
        expect(build(:billable_metric, aggregation_type: agg)).to be_payable_in_advance
      end

      (described_class::AGGREGATION_TYPES.keys - described_class::AGGREGATION_TYPES_PAYABLE_IN_ADVANCE).each do |agg|
        expect(build(:billable_metric, aggregation_type: agg)).not_to be_payable_in_advance
      end
    end
  end

  describe "#pay_in_advance_value_valid?" do
    subject(:billable_metric) { build(:billable_metric, aggregation_type:, field_name: "units") }

    let(:aggregation_type) { "sum_agg" }

    it "accepts a missing or numeric value" do
      expect(billable_metric.pay_in_advance_value_valid?(nil)).to be(true)
      expect(billable_metric.pay_in_advance_value_valid?({})).to be(true)
      expect(billable_metric.pay_in_advance_value_valid?({"units" => "-1.5"})).to be(true)
      expect(billable_metric.pay_in_advance_value_valid?({"units" => 12})).to be(true)
      expect(billable_metric.pay_in_advance_value_valid?({"units" => 0.5})).to be(true)
    end

    it "refuses a value that is not a finite number" do
      expect(billable_metric.pay_in_advance_value_valid?({"units" => "test_001"})).to be(false)
      expect(billable_metric.pay_in_advance_value_valid?({"units" => ""})).to be(false)
      expect(billable_metric.pay_in_advance_value_valid?({"units" => "Infinity"})).to be(false)
      expect(billable_metric.pay_in_advance_value_valid?({"units" => {"nested" => 1}})).to be(false)
    end

    context "when the metric is not a sum" do
      let(:aggregation_type) { "unique_count_agg" }

      it "accepts any value" do
        expect(billable_metric.pay_in_advance_value_valid?({"units" => "test_001"})).to be(true)
      end
    end
  end

  describe "#attached_subscriptions" do
    subject(:billable_metric) { create(:billable_metric, organization:) }

    let_it_be(:organization) { create_default(:organization) }
    let_it_be(:plan, refind: true) { create_default(:plan, organization:) }
    let(:other_plan) { create(:plan, organization:) }

    it "returns subscriptions of plans that have a charge for this billable metric" do
      create(:standard_charge, billable_metric:, plan:, organization:)
      attached_subscription = create(:subscription, plan:, organization:)
      create(:subscription, plan: other_plan, organization:)

      expect(billable_metric.attached_subscriptions).to contain_exactly(attached_subscription)
    end

    it "returns an empty relation when no charge references the billable metric" do
      create(:subscription, plan:, organization:)

      expect(billable_metric.attached_subscriptions).to be_empty
    end

    it "returns a chainable ActiveRecord relation" do
      create(:standard_charge, billable_metric:, plan:, organization:)
      create(:subscription, plan:, organization:)
      create(:subscription, :terminated, plan:, organization:)

      expect(billable_metric.attached_subscriptions.active.count).to eq(1)
    end
  end

  describe "#attached_to_product?" do
    subject(:billable_metric) { create(:billable_metric) }

    it "returns true when a product references the metric" do
      create(:product, organization: billable_metric.organization, billable_metric:)

      expect(billable_metric.attached_to_product?).to be(true)
    end

    it "returns true when the only product referencing the metric is discarded" do
      create(:product, organization: billable_metric.organization, billable_metric:).discard!

      expect(billable_metric.attached_to_product?).to be(true)
    end

    it "returns false when no product references the metric" do
      expect(billable_metric.attached_to_product?).to be(false)
    end

    it "returns false when the product references another metric" do
      create(:product, organization: billable_metric.organization)

      expect(billable_metric.attached_to_product?).to be(false)
    end

    it "returns false when the product belongs to another organization" do
      create(:product, organization: create(:organization), billable_metric:)

      expect(billable_metric.attached_to_product?).to be(false)
    end
  end
end
