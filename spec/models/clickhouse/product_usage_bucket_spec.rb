# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clickhouse::ProductUsageBucket, clickhouse: true do
  subject(:usage_bucket) { create(:clickhouse_product_usage_bucket) }

  it "persists a record via the factory" do
    expect(described_class.where(organization_id: usage_bucket.organization_id).count).to eq(1)
  end

  describe ".table_name" do
    it "is product_usage_buckets_15m" do
      expect(described_class.table_name).to eq("product_usage_buckets_15m")
    end
  end

  describe ".primary_key" do
    it "matches the ClickHouse table ORDER BY and the RisingWave sink's upsert key" do
      expect(described_class.primary_key).to eq(
        ["organization_id", "contract_id", "product_id", "matched_filter_ids", "grouped_by", "bucket"]
      )
    end
  end

  describe "the default scope" do
    it "reads with FINAL" do
      expect(described_class.all.to_sql).to include("FINAL")
    end
  end

  describe "#readonly?" do
    it "is read-only so the RisingWave sink stays the only writer" do
      expect(usage_bucket).to be_readonly
    end

    it "refuses to save" do
      expect { usage_bucket.update(units: "42.0") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
  end
end
