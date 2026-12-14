# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::Reports::SubscriptionSource, clickhouse: {clean_before: true}, transaction: false do
  subject(:source) { described_class.new(organization:, window:, external_customer_id:, external_subscription_id:) }

  let(:organization) { create(:organization) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:charge) { create(:standard_charge, plan:, billable_metric:) }
  let(:charge_filter) { create(:charge_filter, charge:, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, customer:, plan:) }
  let(:other_subscription) { create(:subscription, customer: create(:customer, organization:), plan:) }
  let(:external_customer_id) { nil }
  let(:external_subscription_id) { nil }

  let(:window) do
    RealtimeUsage::Reports::Window.new(
      from_datetime: Time.zone.parse("2026-08-24 09:00:00"),
      to_datetime: Time.zone.parse("2026-08-24 12:00:00"),
      timezone: "UTC"
    )
  end

  def insert_bucket(bucket:, subscription: self.subscription, organization: self.organization, charge_filter_id: "", is_deleted: 0)
    create(
      :clickhouse_usage_bucket,
      subscription:,
      customer: subscription.customer,
      organization:,
      billable_metric:,
      charge:,
      charge_filter_id:,
      bucket:,
      aggregation_type: "sum",
      units: 1,
      is_deleted:
    )
  end

  before do
    insert_bucket(bucket: Time.zone.parse("2026-08-24 09:30:00"), charge_filter_id: charge_filter.id)
    insert_bucket(bucket: Time.zone.parse("2026-08-24 10:00:00"), subscription: other_subscription)
    insert_bucket(bucket: Time.zone.parse("2026-08-24 10:15:00"), is_deleted: 1)
    insert_bucket(bucket: Time.zone.parse("2026-08-24 08:45:00"))
    insert_bucket(bucket: Time.zone.parse("2026-08-24 12:00:00"))
    insert_bucket(bucket: Time.zone.parse("2026-08-24 10:30:00"), organization: create(:organization))
  end

  describe "#scope" do
    it "reads the kept buckets of the organization within the window" do
      expect(source.scope.pluck(:bucket)).to match_array([Time.zone.parse("2026-08-24 09:30:00"), Time.zone.parse("2026-08-24 10:00:00")])
    end

    context "with an external customer id" do
      let(:external_customer_id) { customer.external_id }

      before { customer.discard! }

      it "reads the buckets of that customer, even deleted" do
        expect(source.scope.pluck(:subscription_id)).to eq([subscription.id])
      end
    end

    context "with an external subscription id" do
      let(:external_subscription_id) { other_subscription.external_id }

      it "reads the buckets of that subscription" do
        expect(source.scope.pluck(:subscription_id)).to eq([other_subscription.id])
      end

      context "when the subscription is terminated" do
        before { other_subscription.mark_as_terminated! }

        it "still reads its buckets" do
          expect(source.scope.pluck(:subscription_id)).to eq([other_subscription.id])
        end
      end
    end
  end

  describe "#dimension_key" do
    let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }

    before do
      create(:charge_filter_value, charge_filter:, billable_metric_filter: region, values: %w[eu])
      unused_filter = create(:charge_filter, charge:, organization:)
      create(:charge_filter_value, charge_filter: unused_filter, billable_metric_filter: region, values: %w[us])
    end

    it "keys the filters with usage in the window only" do
      sql = source.dimension_key([billable_metric.code]).sql

      expect(sql).to include(%({"region":["eu"]}))
      expect(sql).not_to include(%({"region":["us"]}))
    end
  end
end
