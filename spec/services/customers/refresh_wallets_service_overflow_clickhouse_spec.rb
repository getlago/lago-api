# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::RefreshWalletsService, :premium, cache: :memory, clickhouse: {clean_before: true} do
  subject(:result) { described_class.call(customer:) }

  let(:organization) { create(:organization, clickhouse_events_store: true, premium_integrations: ["events_targeting_wallets"], feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:, currency: "USD", awaiting_wallet_refresh: true) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, code: "tokens", field_name: "tokens") }
  let(:plan) { create(:plan, organization:, amount_currency: "USD", amount_cents: 0) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:, external_id: "ovf_s1", started_at: Time.zone.parse("2026-11-01")) }
  let(:period_start) { Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true).charges_from_datetime.iso8601 }

  around { |example| travel_to(Time.zone.parse("2026-12-14 12:00:00")) { example.run } }

  before do
    create(:standard_charge, organization:, plan:, billable_metric:, accepts_target_wallet: true, properties: {amount: "1"})
    create(:wallet, customer:, organization:, code: "wallet_a", priority: 1, currency: "USD", balance_cents: 1000, ongoing_balance_cents: 1000, credits_balance: 10, credits_ongoing_balance: 10)
    create(:wallet, customer:, organization:, code: "wallet_b", priority: 2, currency: "USD", balance_cents: 10_000, ongoing_balance_cents: 10_000, credits_balance: 100, credits_ongoing_balance: 100)

    (1..15).each do |i|
      create(
        :clickhouse_events_enriched,
        customer:,
        subscription:,
        billable_metric:,
        transaction_id: "e-#{i}",
        timestamp: Time.current - 20.seconds + i,
        properties: {"tokens" => "1", "target_wallet_code" => "wallet_a"},
        value: "1",
        decimal_value: 1,
        enriched_at: Time.current
      )
    end
  end

  it "finds the overflow of real stamped usage and enqueues the readjustment, writing no marker" do
    result

    expect(result.overflow).to eq({[subscription.id, period_start, billable_metric.id, "wallet_a"] => {"wallet_b" => 500}})
    expect(ActiveJob::Base.queue_adapter.enqueued_jobs.count { it["job_class"] == "WalletStamps::ReadjustJob" }).to eq(1)
    expect(WalletStamps::Readjustments::Marker.read(customer)).to eq({})
  end

  it "plans events 11 to 15 from wallet_a to wallet_b when the job runs, and writes the marker" do
    moves = WalletStamps::ReadjustJob.perform_now(customer).moves

    expect(moves.map { [it.transaction_id, it.from_code, it.to_code, it.kind] }).to eq((11..15).map { ["e-#{it}", "wallet_a", "wallet_b", :move] })
    expect(WalletStamps::Readjustments::Marker.read(customer)[:overflow]).to eq({[subscription.id, period_start, billable_metric.id, "wallet_a"] => {"wallet_b" => 500}})
  end
end
