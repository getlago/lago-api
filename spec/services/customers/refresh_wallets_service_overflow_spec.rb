# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::RefreshWalletsService, cache: :memory do
  subject(:result) { described_class.call(customer:, **options) }

  let(:options) { {} }
  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags:) }
  let(:feature_flags) { ["top_prio_wallet_stamping"] }
  let(:customer) { create(:customer, organization:, awaiting_wallet_refresh: true) }
  let(:wallet_a) { create(:wallet, customer:, organization:, code: "wallet_a", priority: 1, balance_cents: 1000, ongoing_balance_cents: 1000, credits_balance: 10, credits_ongoing_balance: 10) }
  let(:wallet_b) { create(:wallet, customer:, organization:, code: "wallet_b", priority: 2, balance_cents: 10_000, ongoing_balance_cents: 10_000, credits_balance: 100, credits_ongoing_balance: 100) }
  let(:billable_metric) { create(:sum_billable_metric, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, customer:, organization:, plan:) }
  let(:overflow) { 500 }
  let(:split) do
    {
      wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}}},
      wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => overflow}}}
    }
  end
  let(:period) { "2026-12-01T00:00:00Z" }
  let(:marker) { WalletStamps::Readjustments::Marker.read(customer) }
  let(:key) { [subscription.id, period, billable_metric.id, "wallet_a"] }
  let(:usage_result) { Invoices::CustomerUsageService::Result.new.tap { it.invoice = instance_double(Invoice, fees: []) } }

  before do
    wallet_a
    wallet_b
    subscription
    create(:standard_charge, organization:, plan:, billable_metric:, properties: {amount: "1"})

    allow(Invoices::CustomerUsageService).to receive(:call!).and_return(usage_result)

    allow(Wallets::Balance::AllocateOngoingUsageByWalletsService).to receive(:call!) do
      Wallets::Balance::AllocateOngoingUsageByWalletsService::Result.new.tap do
        it.wallet_allocations = {}
        it.billable_metric_amounts = split
      end
    end
  end

  def enqueued_readjustments
    ActiveJob::Base.queue_adapter.enqueued_jobs.select { it["job_class"] == "WalletStamps::ReadjustJob" }
  end

  def scheduled_at
    Time.zone.parse(enqueued_readjustments.first["scheduled_at"])
  end

  def enqueued_count
    enqueued_readjustments.size
  end

  context "when the organization lacks the flag" do
    let(:feature_flags) { [] }

    it "computes no extra split and enqueues nothing" do
      result

      expect(Wallets::Balance::AllocateOngoingUsageByWalletsService).to have_received(:call!).with(hash_including(with_billable_metric_amounts: false))
      expect(enqueued_readjustments).to be_empty
      expect(marker).to eq({})
    end
  end

  context "with the flag and an organization that streams no usage" do
    it "computes the split on every refresh" do
      result

      expect(Wallets::Balance::AllocateOngoingUsageByWalletsService).to have_received(:call!).with(hash_including(with_billable_metric_amounts: true))
    end

    it "stores the split on the wallets" do
      result

      expect(wallet_b.reload.ongoing_billable_metric_amounts).to eq({subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 500}}})
    end
  end

  context "when wallet B covers part of a fee stamped wallet_a" do
    around { |example| travel_to(Time.zone.parse("2026-12-14 12:00:00")) { example.run } }

    it "enqueues one job, delayed by the stamp delay plus 30 seconds" do
      result

      expect(enqueued_readjustments.size).to eq(1)
      expect(scheduled_at).to be_within(1.second).of(Time.current + 150.seconds)
    end

    it "writes no marker, so a dropped enqueue cannot leave the overflow looking planned" do
      result

      expect(marker).to eq({})
    end

    it "returns the overflow, the split and the watermark the job plans with" do
      expect(result.overflow).to eq({key => 500})
      expect(result.billable_metric_amounts).to eq(split)
      expect(result.watermark).to eq(Time.current)
    end

    it "uses the delay of the environment" do
      stub_const("ENV", ENV.to_h.merge("LAGO_WALLET_STAMP_DELAY_SECONDS" => "60"))

      result

      expect(scheduled_at).to be_within(1.second).of(Time.current + 90.seconds)
    end

    it "takes the time before the allocation reads as the watermark" do
      started_at = Time.current
      allow(Wallets::Balance::AllocateOngoingUsageByWalletsService).to receive(:call!) do
        travel(10.seconds)
        Wallets::Balance::AllocateOngoingUsageByWalletsService::Result.new.tap do
          it.wallet_allocations = {}
          it.billable_metric_amounts = split
        end
      end

      expect(result.watermark).to eq(started_at)
    end

    context "with an expected ingestion time" do
      let(:options) { {expected_ingested_at: {"ovf_s1" => 1_765_713_600_123}} }

      it "uses it as the watermark" do
        expect(result.watermark).to eq(Time.zone.at(1_765_713_600.123))
      end
    end

    context "when a job is already queued" do
      around do |example|
        ActiveJob::Uniqueness.reset_manager!
        example.run
        ActiveJob::Uniqueness.test_mode!
      end

      it "leaves it queued and enqueues no second one" do
        described_class.call(customer:)

        expect { described_class.call(customer:) }.not_to change { enqueued_count }
      end
    end

    context "when the marker holds the overflow" do
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => 500}, watermark: 1.hour.ago) }

      it "enqueues nothing and keeps the marker" do
        expect { result }.not_to change { enqueued_count }
        expect(marker[:overflow]).to eq({key => 500})
      end
    end

    context "when the overflow is a cent off the marker" do
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => 501}, watermark: 1.hour.ago) }

      it "enqueues nothing" do
        expect { result }.not_to change { enqueued_count }
      end
    end

    context "when the overflow moved a currency unit off the marker" do
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => 200}, watermark: 1.hour.ago) }

      it "enqueues, and leaves the marker to the job" do
        expect { result }.to change { enqueued_count }.by(1)
        expect(marker[:overflow]).to eq({key => 200})
      end
    end

    context "when the marker holds another key" do
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {[subscription.id, period, billable_metric.id, "wallet_z"] => 500}, watermark: 1.hour.ago) }

      it "enqueues for the new key" do
        expect { result }.to change { enqueued_count }.by(1)
      end
    end

    context "when the refresh is not armed" do
      let(:options) { {arm: false} }

      it "enqueues nothing, writes no marker and still returns the overflow" do
        expect { result }.not_to change { enqueued_count }
        expect(marker).to eq({})
        expect(result.overflow).to eq({key => 500})
      end
    end

    context "when the refresh runs in a transaction that rolls back" do
      it "enqueues nothing" do
        ActiveRecord::Base.transaction(requires_new: true) do
          described_class.call(customer:)
          raise ActiveRecord::Rollback
        end

        expect(enqueued_readjustments).to be_empty
      end
    end

    context "when the customer has another active subscription" do
      before do
        create(:subscription, customer:, organization:, plan: create(:plan, organization:))
        allow(Rails.logger).to receive(:info)
      end

      it "enqueues nothing, logs the skip and records the overflow so it logs once" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=several_subscriptions", "customer_id=#{customer.id}")).once
        expect(marker[:overflow]).to eq({key => 500})

        described_class.call(customer:)

        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=several_subscriptions")).once
      end
    end

    context "when the metric is not a sum" do
      let(:billable_metric) { create(:max_billable_metric, organization:, field_name: "tokens") }

      before { allow(Rails.logger).to receive(:info) }

      it "enqueues nothing and logs the skip with the charge" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=metric_not_supported", "billable_metric_id=#{billable_metric.id}", "charge_id=")).once
      end
    end
  end

  context "when every stamped fee is covered by its own wallet" do
    let(:split) { {wallet_a => {"sub" => {"2026-12-01T00:00:00Z" => {"bm/wallet_a" => 1500}}}, wallet_b => {}} }

    it "enqueues nothing" do
      result

      expect(enqueued_readjustments).to be_empty
    end
  end

  context "when the stamped code is carried by no wallet" do
    let(:split) do
      {
        wallet_a => {"sub" => {"2026-12-01T00:00:00Z" => {"bm/ghost" => 1000}}},
        wallet_b => {"sub" => {"2026-12-01T00:00:00Z" => {"bm/ghost" => 500}}}
      }
    end

    it "never triggers" do
      result

      expect(enqueued_readjustments).to be_empty
    end
  end

  context "when a refresh finds no overflow while the marker holds one" do
    before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => 500}, watermark: 1.hour.ago) }

    it "clears the marker, so an overflow that comes back arms again" do
      split[wallet_b] = {}

      result

      expect(marker).to eq({})
    end
  end
end
