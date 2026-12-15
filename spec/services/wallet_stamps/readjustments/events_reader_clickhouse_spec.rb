# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::EventsReader, clickhouse: {clean_before: true} do
  subject(:rows) { described_class.call!(**params).rows }

  let(:organization) { create(:organization, clickhouse_events_store: true) }
  let(:customer) { create(:customer, organization:) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, code: "tokens", field_name: "tokens") }
  let(:subscription) { create(:subscription, organization:, customer:, external_id: "ovf_s1") }
  let(:base_time) { Time.zone.parse("2026-12-14 10:00:00") }
  let(:params) do
    {
      organization_id: organization.id,
      code: "tokens",
      external_subscription_id: "ovf_s1",
      wallet_codes: ["wallet_a"],
      from: Time.zone.parse("2026-12-01"),
      to: Time.zone.parse("2026-12-31 23:59:59")
    }
  end

  def create_event(transaction_id, seconds, code: "wallet_a", value: 1, enriched_at: base_time, **attributes)
    properties = {"tokens" => value.to_s}
    properties["target_wallet_code"] = code if code

    create(
      :clickhouse_events_enriched,
      {customer:, subscription:, billable_metric:, transaction_id:, timestamp: base_time + seconds, properties:, value: value.to_s, decimal_value: value, enriched_at:}.merge(attributes)
    )
  end

  it "reads the rows of the codes asked for, and only the columns the walk needs" do
    create_event("a-1", 1.25)
    create_event("b-1", 2, code: "wallet_b")

    expect(rows).to eq(
      [described_class::Row.new(transaction_id: "a-1", timestamp: base_time + 1.25, value: BigDecimal("1"), wallet_code: "wallet_a", price_bucket: 0, enriched_at: base_time)]
    )
  end

  it "leaves out the billed set: dated up to the time cut and enriched up to the ingestion cut, a late-enriched one is read" do
    create_event("a-1", 1, enriched_at: base_time)
    create_event("a-2", 5, enriched_at: base_time)
    create_event("a-3", 6, enriched_at: base_time)
    create_event("a-4", 2, enriched_at: base_time + 2.minutes)
    billed = [{price_bucket: 0, wallet_code: "wallet_a", time_cut: base_time + 5, ingestion_cut: base_time + 1.minute}]

    expect(described_class.call!(**params, billed:).rows.map(&:transaction_id)).to eq(%w[a-4 a-3])
  end

  it "reads no row that carries no wallet code" do
    create_event("a-1", 1)
    create_event("none-1", 2, code: nil)

    expect(rows.map(&:transaction_id)).to eq(%w[a-1])
  end

  it "reads the rows of a readjustment and the original they belong to, whatever code that has" do
    create_event("x-1", 1, code: "wallet_b")
    create_event("x-1-wallet-readjustment-reversal", 1, code: "wallet_b", value: -1)
    create_event("x-1-wallet-readjustment-replacement", 1, code: "wallet_c")
    create_event("y-1", 2, code: "wallet_b")

    expect(rows.map(&:transaction_id)).to eq(%w[x-1 x-1-wallet-readjustment-replacement x-1-wallet-readjustment-reversal])
  end

  it "reads the rows of the metric, the subscription and the period asked for" do
    create_event("a-1", 1)
    create_event("late", 3.months.to_i)
    create_event("other-metric", 2, code: "wallet_a", billable_metric: create(:sum_billable_metric, organization:, code: "images", field_name: "images"))

    expect(rows.map(&:transaction_id)).to eq(%w[a-1])
  end

  context "with a watermark" do
    before { params[:watermark] = base_time + 1.minute }

    it "reads the rows enriched up to it" do
      create_event("a-1", 1, enriched_at: base_time)
      create_event("a-2", 2, enriched_at: base_time + 2.minutes)

      expect(rows.map(&:transaction_id)).to eq(%w[a-1])
    end
  end

  context "with the conditions of a charge filter" do
    before { params[:price_bucket_conditions] = ["properties['model'] = 'pro'"] }

    it "numbers the position of the filter that bills the row, 0 for the charge's own price" do
      create_event("a-1", 1, properties: {"tokens" => "1", "target_wallet_code" => "wallet_a", "model" => "pro"})
      create_event("a-2", 2)

      expect(rows.map(&:price_bucket)).to eq([1, 0])
    end
  end
end
