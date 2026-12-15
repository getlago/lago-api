# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::BilledUnitsReader, clickhouse: {clean_before: true} do
  subject(:sums) { described_class.call!(**params).sums }

  let(:organization) { create(:organization, clickhouse_events_store: true) }
  let(:customer) { create(:customer, organization:) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, code: "tokens", field_name: "tokens") }
  let(:subscription) { create(:subscription, organization:, customer:, external_id: "ovf_s1") }
  let(:base_time) { Time.zone.parse("2026-12-14 10:00:00") }
  let(:time_cut) { base_time + 5.seconds }
  let(:ingestion_cut) { base_time + 1.minute }
  let(:params) do
    {
      organization_id: organization.id,
      code: "tokens",
      external_subscription_id: "ovf_s1",
      from: Time.zone.parse("2026-12-01"),
      to: Time.zone.parse("2026-12-31 23:59:59"),
      billed: [{price_bucket: 0, wallet_code: "wallet_a", time_cut:, ingestion_cut:}]
    }
  end

  def create_event(transaction_id, timestamp, enriched_at: base_time, code: "wallet_a", value: 1)
    create(
      :clickhouse_events_enriched,
      customer:, subscription:, billable_metric:, transaction_id:, timestamp:, enriched_at:,
      properties: {"tokens" => value.to_s, "target_wallet_code" => code}, value: value.to_s, decimal_value: value
    )
  end

  it "sums the events dated up to the time cut and enriched up to the ingestion cut" do
    create_event("a-1", time_cut - 4.seconds)
    create_event("a-2", time_cut)
    create_event("a-3", time_cut + 1.second)
    create_event("a-4", time_cut - 3.seconds, enriched_at: ingestion_cut + 1.second)

    expect(sums).to eq([BigDecimal(2)])
  end

  it "counts an event enriched exactly at the ingestion cut" do
    create_event("a-1", time_cut - 1.second, enriched_at: ingestion_cut)

    expect(sums).to eq([BigDecimal(1)])
  end

  it "sums the events of the wallet code of each group" do
    create_event("a-1", time_cut - 1.second)
    create_event("b-1", time_cut - 1.second, code: "wallet_b", value: 4)
    params[:billed] << {price_bucket: 0, wallet_code: "wallet_b", time_cut:, ingestion_cut:}

    expect(sums).to eq([BigDecimal(1), BigDecimal(4)])
  end

  it "sums nothing when no event is billed" do
    expect(sums).to eq([BigDecimal(0)])
  end
end
