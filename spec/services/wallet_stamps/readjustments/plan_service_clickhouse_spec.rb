# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::PlanService, cache: :memory, clickhouse: {clean_before: true}, premium: true do
  subject(:result) { described_class.call!(customer:, watermark:) }

  let(:organization) { create(:organization, clickhouse_events_store: true, premium_integrations: ["events_targeting_wallets"], feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, code: "tokens", field_name: "tokens") }
  let(:plan) { create(:plan, organization:, amount_currency: "USD", amount_cents: 0) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:, external_id: "ovf_s1", started_at: Time.zone.parse("2026-11-01")) }
  let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:, accepts_target_wallet: true, properties: {amount: "1"}) }
  let(:period_dates) { Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true) }
  let(:period_start) { period_dates.charges_from_datetime.iso8601 }
  let(:base_time) { Time.zone.parse("2026-12-14 10:00:00") }
  let(:watermark) { nil }
  let(:share) { 1000 }
  let(:payers) { {"wallet_b" => 500} }

  around { |example| travel_to(Time.zone.parse("2026-12-14 12:00:00")) { example.run } }

  before do
    charge
    split("wallet_a", 1, "wallet_a" => share)
    payers.each_with_index { |(code, cents), index| split(code, index + 2, "wallet_a" => cents) }
  end

  def split(code, priority, entries)
    amounts = {subscription.id => {period_start => entries.transform_keys { "#{billable_metric.id}/#{it}" }}}

    create(:wallet, customer:, organization:, code:, priority:, ongoing_billable_metric_amounts: amounts)
  end

  def create_event(transaction_id, seconds, value: 1, code: "wallet_a", properties: {}, enriched_at: Time.current)
    properties = properties.merge("tokens" => value.to_s)
    properties = properties.merge("target_wallet_code" => code) if code

    create(
      :clickhouse_events_enriched,
      customer:,
      subscription:,
      billable_metric:,
      transaction_id:,
      timestamp: base_time + seconds,
      properties:,
      value: value.to_s,
      decimal_value: value,
      enriched_at:
    )
  end

  def moves
    result.moves.map { [it.transaction_id, it.from_code, it.to_code, it.kind] }
  end

  it "plans events 11 to 15 of the worked example from A to B" do
    (1..15).each { create_event("e-#{it}", it) }

    expect(moves).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
  end

  it "reads no event without a wallet code" do
    (1..15).each { create_event("e-#{it}", it, code: (it == 15) ? nil : "wallet_a") }

    expect(moves).to eq((11..14).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
  end

  it "plans a late event's neighbour: the event now past the share" do
    (1..10).each { create_event("e-#{it}", it) }
    create_event("late-0", 0)

    expect(moves).to eq([["e-10", "wallet_a", "wallet_b", :move]])
  end

  context "with a watermark" do
    let(:watermark) { Time.current - 1.minute }

    it "counts only the rows enriched up to it" do
      (1..12).each { create_event("e-#{it}", it, enriched_at: Time.current - 2.minutes) }
      (13..15).each { create_event("e-#{it}", it, enriched_at: Time.current) }

      expect(moves).to eq([["e-11", "wallet_a", "wallet_b", :move], ["e-12", "wallet_a", "wallet_b", :move]])
    end
  end

  it "plans nothing when the earlier moves are already stored" do
    (1..10).each { create_event("e-#{it}", it) }
    (11..15).each do |i|
      create_event("e-#{i}", i)
      create_event("e-#{i}-wallet-readjustment-reversal", i, value: -1)
      create_event("e-#{i}-wallet-readjustment-replacement", i, code: "wallet_b")
    end
    Wallet.find_by!(code: "wallet_a").update!(ongoing_billable_metric_amounts: {subscription.id => {period_start => {"#{billable_metric.id}/wallet_a" => 1000}}})
    Wallet.find_by!(code: "wallet_b").update!(ongoing_billable_metric_amounts: {subscription.id => {period_start => {"#{billable_metric.id}/wallet_b" => 500}}})

    expect(moves).to eq([])
  end

  it "skips a period a finalized progressive billing invoice made, and reads nothing" do
    invoice = create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing)
    Invoices::CreateInvoiceSubscriptionService.call!(invoice:, subscriptions: [subscription], timestamp: Time.current.to_i, invoicing_reason: :progressive_billing)
    (1..15).each { create_event("e-#{it}", it) }

    expect(moves).to eq([])
    expect(result.skipped).to include(hash_including(reason: :progressive_invoice_in_period))
  end

  context "with a charge filter priced apart" do
    let(:share) { 600 }
    let(:payers) { {"wallet_b" => 600} }

    before do
      filter = create(:billable_metric_filter, billable_metric:, key: "model", values: %w[pro basic])
      charge_filter = create(:charge_filter, charge:, properties: {amount: "5"})
      create(:charge_filter_value, charge_filter:, billable_metric_filter: filter, values: %w[pro])
    end

    it "prices the matching events with the filter's amount" do
      create_event("m-1", 1, properties: {"model" => "pro"})
      create_event("m-2", 2)
      create_event("m-3", 3, properties: {"model" => "pro"})
      create_event("m-4", 4)

      expect(moves.map(&:first)).to eq(%w[m-3 m-4])
    end
  end

  describe WalletStamps::Readjustments::EventsReader do
    it "reads five columns and no property map" do
      expect(described_class::Row.members).to eq(%i[transaction_id timestamp value wallet_code price_bucket])
    end
  end
end
