# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::EventsReader do
  subject(:rows) { described_class.call!(**params).rows }

  let(:params) do
    {
      organization_id: "org_1",
      code: "tokens",
      external_subscription_id: "ovf_s1",
      wallet_codes: %w[wallet_a wallet_b],
      from: Time.zone.parse("2026-12-01"),
      to: Time.zone.parse("2026-12-31 23:59:59"),
      watermark: Time.zone.parse("2026-12-14 10:00:00")
    }
  end
  let(:sqls) { [] }
  let(:connection) { instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter) }
  let(:sql) { sqls.sole }
  let(:clickhouse_rows) { [] }

  before do
    allow(connection).to receive(:select_all) do |statement|
      sqls << statement
      clickhouse_rows
    end
    allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_yield(connection)
  end

  it "reads the rows of the codes asked for, the rows of a readjustment and the originals those rows belong to" do
    rows

    expect(sql).to include("properties['target_wallet_code'] IN ('wallet_a','wallet_b')")
    expect(sql).to include("transaction_id LIKE '%-wallet-readjustment-%'")
    expect(sql).to include("transaction_id IN (SELECT replaceRegexpOne(transaction_id")
  end

  context "with a billed set" do
    let(:billed) { [{price_bucket: 0, wallet_code: "wallet_a", time_cut: Time.zone.parse("2026-12-14 10:00:05"), ingestion_cut: Time.zone.parse("2026-12-14 10:01:00")}] }
    let(:condition) { "NOT ((0 = 0 AND properties['target_wallet_code'] = 'wallet_a' AND timestamp <= '2026-12-14 10:00:05' AND enriched_at <= '2026-12-14 10:01:00'))" }

    before { described_class.call!(**params, billed:) }

    it "leaves it out of the rows" do
      expect(sql.scan(condition).size).to eq(1)
      expect(sql.index(condition)).to be < sql.index("transaction_id IN (")
    end

    it "keeps it out of the lookup of the originals, which reads no property of the period's rows: the main read drops the billed originals" do
      subquery = sql[/\(SELECT replaceRegexpOne.*?readjustment-%'\)/m]

      expect(subquery).to include("replaceRegexpOne(transaction_id")
      expect(subquery).not_to include("properties")
      expect(subquery).to include("enriched_at <= '2026-12-14 10:00:00'")
    end
  end

  it "bounds every read by the organization, the metric, the subscription, the period and the watermark" do
    rows

    expect(sql).to include("organization_id = 'org_1' AND code = 'tokens' AND external_subscription_id = 'ovf_s1'")
    expect(sql).to include("timestamp >= '2026-12-01 00:00:00'")
    expect(sql).to include("enriched_at <= '2026-12-14 10:00:00'")
  end

  it "selects the time each row was enriched, which a writer checks against the ingestion cut" do
    rows

    expect(sql).to match(/SELECT transaction_id, timestamp, decimal_value, .* AS wallet_code, .* AS price_bucket, enriched_at FROM/)
  end

  it "reads rows of one stored version only, in time order" do
    rows

    expect(sql).to include("FROM events_enriched FINAL")
    expect(sql).to include("ORDER BY timestamp ASC, transaction_id ASC")
  end

  context "with the row ClickHouse returns" do
    let(:clickhouse_rows) do
      [{"transaction_id" => "a-1", "timestamp" => "2026-12-14 10:00:01.250", "decimal_value" => BigDecimal("1.5"), "wallet_code" => "wallet_a", "price_bucket" => 1, "enriched_at" => "2026-12-14 10:00:02.500"}]
    end

    it "turns the timestamp, which comes back as a string, into a UTC time" do
      expect(rows.sole).to have_attributes(
        transaction_id: "a-1",
        timestamp: Time.utc(2026, 12, 14, 10, 0, 1.25r),
        value: BigDecimal("1.5"),
        wallet_code: "wallet_a",
        price_bucket: 1,
        enriched_at: Time.utc(2026, 12, 14, 10, 0, 2.5r)
      )
      expect(rows.sole.timestamp).to be_an_instance_of(Time)
      expect(rows.sole.timestamp).to be_utc
      expect(rows.sole.enriched_at).to be_an_instance_of(Time)
      expect(rows.sole.enriched_at).to be_utc
    end
  end

  it "parses timestamps without a time zone lookup per row, which costs seconds on hundreds of thousands" do
    row = {"transaction_id" => "a-1", "timestamp" => "2026-12-14 10:00:01.250", "decimal_value" => 1, "wallet_code" => "wallet_a", "price_bucket" => 0, "enriched_at" => "2026-12-14 10:00:02.500"}
    described_class.call!(**params)
    lookups = 0
    allow(ActiveSupport::TimeZone).to receive(:[]).and_wrap_original { |original, *args| (lookups += 1) && original.call(*args) }
    clickhouse_rows.replace([row] * 5)

    described_class.call!(**params)

    expect(lookups).to eq(0)
  end

  it "keeps the deduplication of FINAL to the main read: the set of originals needs none" do
    rows

    expect(sql.scan("FINAL").size).to eq(1)
    expect(sql).to include("FROM events_enriched FINAL WHERE")
  end

  it "reads no wallet code that is empty" do
    expect(sql_for(wallet_codes: [])).not_to include("target_wallet_code'] IN ()")
  end

  def sql_for(**overrides)
    described_class.call!(**params, **overrides)
    sqls.last
  end
end
