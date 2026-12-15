# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::BilledUnitsReader do
  subject(:sums) { described_class.call!(**params).sums }

  let(:params) do
    {
      organization_id: "org_1",
      code: "tokens",
      external_subscription_id: "ovf_s1",
      from: Time.zone.parse("2026-12-01"),
      to: Time.zone.parse("2026-12-31 23:59:59"),
      billed: [
        {price_bucket: 0, wallet_code: "wallet_a", time_cut: Time.zone.parse("2026-12-14 10:00:05"), ingestion_cut: Time.zone.parse("2026-12-14 10:01:00")},
        {price_bucket: 1, wallet_code: "wallet_b", time_cut: Time.zone.parse("2026-12-14 10:00:05"), ingestion_cut: Time.zone.parse("2026-12-14 10:01:00")}
      ],
      price_bucket_conditions: ["properties['model'] = 'pro'"]
    }
  end
  let(:sqls) { [] }
  let(:connection) { instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter) }

  before do
    allow(connection).to receive(:select_all) do |statement|
      sqls << statement
      [{"billed_0" => "5.0", "billed_1" => "0"}]
    end
    allow(Events::Stores::Utils::ClickhouseConnection).to receive(:connection_with_retry).and_yield(connection)
  end

  it "sums the decimal values of each billed group, bounded by the organization, the metric, the subscription and the period" do
    expect(sums).to eq([BigDecimal("5"), BigDecimal("0")])
    expect(sqls.sole).to include("sumIf(decimal_value, multiIf(properties['model'] = 'pro', 1, 0) = 0 AND properties['target_wallet_code'] = 'wallet_a' AND timestamp <= '2026-12-14 10:00:05' AND enriched_at <= '2026-12-14 10:01:00') AS billed_0")
    expect(sqls.sole).to include("multiIf(properties['model'] = 'pro', 1, 0) = 1 AND properties['target_wallet_code'] = 'wallet_b'")
    expect(sqls.sole).to include("organization_id = 'org_1' AND code = 'tokens' AND external_subscription_id = 'ovf_s1'")
  end

  it "reads no further than the latest time cut, as every sum needs a timestamp up to its own cut" do
    sums

    expect(sqls.sole).to include("timestamp >= '2026-12-01 00:00:00' AND timestamp <= '2026-12-14 10:00:05'")
    expect(sqls.sole).not_to include("2026-12-31")
  end

  context "when a cut is after the end of the period" do
    before { params[:to] = Time.zone.parse("2026-12-10") }

    it "keeps the end of the period" do
      sums

      expect(sqls.sole).to include("timestamp <= '2026-12-10 00:00:00'")
    end
  end
end
