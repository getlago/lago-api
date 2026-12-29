# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "recipes:realtime_usage:compare_contract_usage", :premium do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["recipes:realtime_usage:compare_contract_usage"] }

  let(:organization) { create(:organization, :ingesting_realtime_usage, clickhouse_events_store: true, feature_flags: %w[product_catalog realtime_usage]) }
  let(:contract) { create(:contract, organization:, status: :active) }
  let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
  let(:csv_path) { Rails.root.join("tmp", "contract_usage_comparison_spec_#{SecureRandom.hex(4)}.csv").to_s }
  let(:segment_started_at) { Time.zone.parse("2027-02-01") }
  let(:bucket_units) { BigDecimal(10) }
  let(:served_segments_count) { 1 }

  let(:row) do
    RealtimeUsage::CompareContractUsageService::Row.new(
      contract_rate_card_id: contract_rate_card.id,
      segment_started_at:,
      product_filter_id: nil,
      grouped_by: {},
      bucket_units:,
      events_units: BigDecimal(10),
      bucket_amount_cents: 1000,
      events_amount_cents: 1000,
      bucket_events_count: 4,
      events_events_count: 4
    )
  end

  let(:comparison) do
    RealtimeUsage::CompareContractUsageService::Result.new.tap do
      it.rows = [row]
      it.differences = [row].select(&:different?)
      it.eligible_segments_count = 1
      it.served_segments_count = served_segments_count
      it.rechecked = false
    end
  end

  before do
    ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
    Rake.application.rake_require("tasks/recipes/realtime_usage")
    Rake::Task.define_task(:environment)
    task.reenable

    allow(Events::Stores::StoreFactory).to receive(:supports_clickhouse?).and_return(true)
    allow(RealtimeUsage::CompareContractUsageService).to receive(:call).and_return(comparison)
    allow($stdin).to receive(:gets).and_return(*[organization.id, "y", contract.id, csv_path].map { "#{it}\n" })
  end

  after do
    ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil
    FileUtils.rm_f(csv_path)
  end

  it "compares the given contract and writes one CSV row per segment, filter and group" do
    expect { task.invoke }.to output(/No mismatch over the segments actually served/).to_stdout

    csv = CSV.read(csv_path)
    expect(csv.first).to eq(CONTRACT_USAGE_CSV_HEADERS)
    expect(csv.second).to eq(
      [
        contract.id, contract.external_id, contract_rate_card.id, segment_started_at.iso8601,
        nil, "{}", "10.0", "10.0", "1000", "1000", "4", "4"
      ]
    )
  end

  context "when the organization does not ingest" do
    let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: %w[product_catalog]) }

    it "aborts, as its buckets hold nothing to compare" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/add the realtime_usage flag first/).to_stderr.and output.to_stdout
      expect(RealtimeUsage::CompareContractUsageService).not_to have_received(:call)
    end
  end

  context "when a row mismatches" do
    let(:bucket_units) { BigDecimal(12) }

    it "reports the mismatch" do
      expect { task.invoke }.to output(/Mismatches detected, investigate before enabling the organization/).to_stdout
    end
  end

  context "when the comparison fails" do
    let(:comparison) do
      RealtimeUsage::CompareContractUsageService::Result.new.tap do
        it.service_failure!(code: "usage_buckets_read_failure", message: "ClickHouse is unreachable")
      end
    end

    it "counts the failure and writes no row" do
      expect { task.invoke }.to output(/Contract #{contract.id}: FAILED.*contracts compared: +0 \(1 failed\)/m).to_stdout
      expect(CSV.read(csv_path)).to eq([CONTRACT_USAGE_CSV_HEADERS])
    end
  end

  context "when no contract is named" do
    before do
      create(:contract, organization:, status: :terminated)
      allow($stdin).to receive(:gets).and_return(*[organization.id, "y", "", "", csv_path].map { "#{it}\n" })
    end

    it "samples the active contracts" do
      expect { task.invoke }.to output(/Comparing 1 contract\(s\)/).to_stdout
      expect(RealtimeUsage::CompareContractUsageService).to have_received(:call).once.with(contract:)
    end
  end

  context "when the organization is not on the product events pipeline" do
    before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

    it "aborts without comparing" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/not on the product events pipeline/).to_stderr
      expect(RealtimeUsage::CompareContractUsageService).not_to have_received(:call)
    end
  end

  context "when nothing was served" do
    let(:served_segments_count) { 0 }

    it "says the run proves nothing" do
      expect { task.invoke }.to output(/Nothing was served from the buckets/).to_stdout
    end
  end
end
