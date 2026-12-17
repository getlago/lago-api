# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage::Reports::ProductSource, clickhouse: {clean_before: true}, transaction: false do
  subject(:source) { described_class.new(organization:, window:, external_customer_id:, external_contract_id:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, customer:, organization:) }
  let(:other_contract) { create(:contract, customer: create(:customer, organization:), organization:) }
  let(:product) { create(:product, organization:) }
  let(:product_filter) { create(:product_filter, organization:, product:) }
  let(:external_customer_id) { nil }
  let(:external_contract_id) { nil }

  let(:window) do
    RealtimeUsage::Reports::Window.new(
      from_datetime: Time.zone.parse("2026-08-24 09:00:00"),
      to_datetime: Time.zone.parse("2026-08-24 12:00:00"),
      timezone: "UTC"
    )
  end

  def insert_bucket(bucket:, contract: self.contract, organization: self.organization, product_filters: [], is_deleted: 0)
    create(:clickhouse_product_usage_bucket, contract:, organization:, product:, product_filters:, bucket:, is_deleted:)
  end

  before do
    insert_bucket(bucket: Time.zone.parse("2026-08-24 09:30:00"), product_filters: [product_filter])
    insert_bucket(bucket: Time.zone.parse("2026-08-24 10:00:00"), contract: other_contract)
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
        expect(source.scope.pluck(:contract_id)).to eq([contract.id])
      end
    end

    context "with an external contract id" do
      let(:external_contract_id) { contract.external_id }

      it "reads the buckets of that contract" do
        expect(source.scope.pluck(:contract_id)).to eq([contract.id])
      end

      context "when a terminated contract carried the external id before it" do
        let(:replacement) { create(:contract, customer:, organization:, external_id: contract.external_id) }

        before do
          contract.update!(status: :terminated, terminated_at: Time.zone.parse("2026-08-24 10:00:00"))
          insert_bucket(bucket: Time.zone.parse("2026-08-24 11:00:00"), contract: replacement)
        end

        it "reads the buckets of both" do
          expect(source.scope.pluck(:contract_id)).to match_array([contract.id, replacement.id])
        end
      end
    end
  end

  describe "#dimension_key" do
    let(:region) { create(:billable_metric_filter, billable_metric: product.billable_metric, key: "region", values: %w[eu us]) }

    before do
      create(:product_filter_value, organization:, product_filter:, billable_metric_filter: region, value: "eu")
      out_of_window_filter = create(:product_filter, organization:, product:)
      create(:product_filter_value, organization:, product_filter: out_of_window_filter, billable_metric_filter: region, value: "us")
      insert_bucket(bucket: Time.zone.parse("2026-08-24 08:45:00"), product_filters: [out_of_window_filter])
    end

    it "keys the matched filters with usage in the window only" do
      sql = source.dimension_key([product.billable_metric.code]).sql

      expect(sql).to include(%({"region":["eu"]}))
      expect(sql).not_to include(%({"region":["us"]}))
    end
  end
end
