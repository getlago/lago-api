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
  let(:subscription) { create(:subscription, customer:, organization:, plan:, started_at: Time.zone.parse("2026-11-01")) }
  let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:, properties: {amount: "1"}) }
  let(:overflow) { 500 }
  let(:split) do
    {
      wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}}},
      wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => overflow}}}
    }
  end
  let(:period) { Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true).charges_from_datetime.iso8601 }
  let(:marker) { WalletStamps::Readjustments::Marker.read(customer) }
  let(:skipped) { WalletStamps::Readjustments::Marker.read_skip(customer) }
  let(:key) { [subscription.id, period, billable_metric.id, "wallet_a"] }
  let(:usage_result) { Invoices::CustomerUsageService::Result.new.tap { it.invoice = instance_double(Invoice, fees: []) } }

  around { |example| travel_to(Time.zone.parse("2026-12-14 12:00:00")) { example.run } }

  before do
    wallet_a
    wallet_b
    subscription
    charge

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
      expect(result.overflow).to eq({key => {"wallet_b" => 500}})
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
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}}) }

      it "enqueues nothing and keeps the marker" do
        expect { result }.not_to change { enqueued_count }
        expect(marker[:overflow]).to eq({key => {"wallet_b" => 500}})
      end
    end

    context "when the overflow is a cent off the marker" do
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 501}}) }

      it "enqueues nothing" do
        expect { result }.not_to change { enqueued_count }
      end
    end

    context "when the overflow moved a currency unit off the marker" do
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 200}}) }

      it "enqueues, and leaves the marker to the job" do
        expect { result }.to change { enqueued_count }.by(1)
        expect(marker[:overflow]).to eq({key => {"wallet_b" => 200}})
      end
    end

    context "when the marker and the skip entry between them hold the whole overflow" do
      let(:other_key) { [subscription.id, "2026-10-01T00:00:00Z", billable_metric.id, "wallet_a"] }
      let(:split) do
        {
          wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}, "2026-10-01T00:00:00Z" => {"#{billable_metric.id}/wallet_a" => 1000}}},
          wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 500}, "2026-10-01T00:00:00Z" => {"#{billable_metric.id}/wallet_a" => 700}}}
        }
      end

      before do
        WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}})
        WalletStamps::Readjustments::Marker.write_skip(customer, overflow: {other_key => {"wallet_b" => 700}})
      end

      it "enqueues nothing: a refresh does not arm every time for the keys a run skipped" do
        expect { result }.not_to change { enqueued_count }
      end
    end

    context "when a run planned one key and the skip of the other has expired" do
      let(:other_period) { "2026-10-01T00:00:00Z" }
      let(:other_key) { [subscription.id, other_period, billable_metric.id, "wallet_a"] }
      let(:split) do
        {
          wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}, other_period => {"#{billable_metric.id}/wallet_a" => 1000}}},
          wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 500}, other_period => {"#{billable_metric.id}/wallet_a" => 700}}}
        }
      end

      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}}) }

      it "asks the guard about the other key alone, and arms nothing while it is still skipped" do
        allow(WalletStamps::Readjustments::Eligibility).to receive(:call!).and_call_original

        expect { result }.not_to change { enqueued_count }
        expect(WalletStamps::Readjustments::Eligibility).to have_received(:call!).with(hash_including(overflow: {other_key => {"wallet_b" => 700}}))
        expect(skipped).to eq({overflow: {other_key => {"wallet_b" => 700}}})
        expect(marker).to eq({overflow: {key => {"wallet_b" => 500}}})
      end

      context "when a skipped key was carried forward by the skip of another, past the hour of its own" do
        let(:third_period) { "2026-09-01T00:00:00Z" }
        let(:third_key) { [subscription.id, third_period, billable_metric.id, "wallet_a"] }
        let(:split) do
          {
            wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}, other_period => {"#{billable_metric.id}/wallet_a" => 1000}, third_period => {"#{billable_metric.id}/wallet_a" => 1000}}},
            wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 500}, other_period => {"#{billable_metric.id}/wallet_a" => 700}, third_period => {"#{billable_metric.id}/wallet_a" => 300}}}
          }
        end

        before do
          marker = WalletStamps::Readjustments::Marker
          now = Time.current

          travel_to(now - 61.minutes)
          marker.write_skip(customer, overflow: {other_key => {"wallet_b" => 700}})
          travel_to(now - 30.minutes)
          known = marker.known(customer)
          marker.write_skip(customer, overflow: known[:skipped].merge(third_key => {"wallet_b" => 300}), skipped_at: known[:skipped_at])
          travel_to(now)

          invoice = create(:invoice, :draft, customer:, organization:)
          create(:invoice_subscription, invoice:, subscription:, organization:, charges_from_datetime: Time.zone.parse(other_period), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59.999999"))
        end

        it "asks the guard about it again, as its own hour is over, and arms once it is plannable" do
          expect { result }.to change { enqueued_count }.by(1)
        end
      end

      context "when another key that cannot be planned appears while an earlier one is skipped" do
        let(:third_period) { "2026-09-01T00:00:00Z" }
        let(:third_key) { [subscription.id, third_period, billable_metric.id, "wallet_a"] }
        let(:split) do
          {
            wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}, other_period => {"#{billable_metric.id}/wallet_a" => 1000}, third_period => {"#{billable_metric.id}/wallet_a" => 1000}}},
            wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 500}, other_period => {"#{billable_metric.id}/wallet_a" => 700}, third_period => {"#{billable_metric.id}/wallet_a" => 300}}}
          }
        end

        before do
          WalletStamps::Readjustments::Marker.write_skip(customer, overflow: {other_key => {"wallet_b" => 700}})
          allow(Rails.logger).to receive(:info)
          allow(WalletStamps::Readjustments::Eligibility).to receive(:call!).and_call_original
        end

        it "asks the guard about the new one only, arms nothing, logs its skip once and keeps both skipped" do
          expect { result }.not_to change { enqueued_count }

          expect(WalletStamps::Readjustments::Eligibility).to have_received(:call!).with(hash_including(overflow: {third_key => {"wallet_b" => 300}})).once
          expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=period_not_open", "period_start=#{third_period}")).once
          expect(skipped).to eq({overflow: {other_key => {"wallet_b" => 700}, third_key => {"wallet_b" => 300}}})
        end
      end

      context "when a key that cannot be planned appears while an earlier one was skipped half an hour ago" do
        let(:third_period) { "2026-09-01T00:00:00Z" }
        let(:third_key) { [subscription.id, third_period, billable_metric.id, "wallet_a"] }
        let(:split) do
          {
            wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}, other_period => {"#{billable_metric.id}/wallet_a" => 1000}, third_period => {"#{billable_metric.id}/wallet_a" => 1000}}},
            wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 500}, other_period => {"#{billable_metric.id}/wallet_a" => 700}, third_period => {"#{billable_metric.id}/wallet_a" => 300}}}
          }
        end

        before do
          now = Time.current
          travel_to(now - 30.minutes)
          WalletStamps::Readjustments::Marker.write_skip(customer, overflow: {other_key => {"wallet_b" => 700}})
          travel_to(now)
        end

        it "keeps the time of the earlier skip and stamps the new key now" do
          result

          expect(WalletStamps::Readjustments::Marker.known(customer)[:skipped_at]).to eq({other_key => Time.current - 30.minutes, third_key => Time.current})
        end
      end

      context "when a skipped key moved and is still skipped" do
        let(:other_period) { "2026-10-01T00:00:00Z" }

        before do
          now = Time.current
          travel_to(now - 30.minutes)
          WalletStamps::Readjustments::Marker.write_skip(customer, overflow: {other_key => {"wallet_b" => 300}})
          travel_to(now)
        end

        it "restarts its hour, as the guard was asked about it just now" do
          result

          expect(WalletStamps::Readjustments::Marker.known(customer)[:skipped_at]).to eq({other_key => Time.current})
        end
      end

      context "when the reason of the skip is gone" do
        before do
          invoice = create(:invoice, :draft, customer:, organization:)
          create(:invoice_subscription, invoice:, subscription:, organization:, charges_from_datetime: Time.zone.parse(other_period), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59.999999"))
        end

        it "arms" do
          expect { result }.to change { enqueued_count }.by(1)
          expect(skipped).to eq({})
        end
      end
    end

    context "when the same total is paid by another wallet, as when B is drained and C takes the bucket" do
      let(:wallet_c) { create(:wallet, customer:, organization:, code: "wallet_c", priority: 3, balance_cents: 10_000, ongoing_balance_cents: 10_000, credits_balance: 100, credits_ongoing_balance: 100) }
      let(:split) do
        {
          wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}}},
          wallet_b => {},
          wallet_c => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 500}}}
        }
      end

      before do
        wallet_c
        WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}})
      end

      it "arms, as the events of the bucket have to move again" do
        expect { result }.to change { enqueued_count }.by(1)
        expect(result.overflow).to eq({key => {"wallet_c" => 500}})
      end

      context "when only under 100 subunits moved between payers the key already had" do
        let(:split) do
          {
            wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000}}},
            wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 250}}},
            wallet_c => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 250}}}
          }
        end

        before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 300, "wallet_c" => 200}}) }

        it "enqueues nothing" do
          expect { result }.not_to change { enqueued_count }
        end
      end
    end

    context "when a key stops overflowing while another one still does" do
      let(:other_period) { "2026-10-01T00:00:00Z" }
      let(:other_key) { [subscription.id, other_period, billable_metric.id, "wallet_a"] }
      let(:split) do
        {
          wallet_a => {subscription.id => {other_period => {"#{billable_metric.id}/wallet_a" => 1000}}},
          wallet_b => {subscription.id => {other_period => {"#{billable_metric.id}/wallet_a" => 900}}}
        }
      end

      before do
        invoice = create(:invoice, :draft, customer:, organization:)
        create(:invoice_subscription, invoice:, subscription:, organization:, charges_from_datetime: Time.zone.parse(other_period), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59.999999"))
        WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}, other_key => {"wallet_b" => 700}})
      end

      it "drops it from the marker on the arming refresh, so it arms when it comes back at the amount it had" do
        expect { result }.to change { enqueued_count }.by(1)
        expect(marker).to eq({overflow: {other_key => {"wallet_b" => 700}}})

        split[wallet_a][subscription.id][period] = {"#{billable_metric.id}/wallet_a" => 1000}
        split[wallet_b][subscription.id][period] = {"#{billable_metric.id}/wallet_a" => 500}
        split[wallet_b][subscription.id][other_period] = {"#{billable_metric.id}/wallet_a" => 700}

        expect { described_class.call(customer:) }.to change { enqueued_count }.by(1)
      end
    end

    context "when a key stops overflowing and the other one is unchanged" do
      let(:other_period) { "2026-10-01T00:00:00Z" }
      let(:other_key) { [subscription.id, other_period, billable_metric.id, "wallet_a"] }
      let(:split) do
        {
          wallet_a => {subscription.id => {other_period => {"#{billable_metric.id}/wallet_a" => 1000}}},
          wallet_b => {subscription.id => {other_period => {"#{billable_metric.id}/wallet_a" => 700}}}
        }
      end

      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}, other_key => {"wallet_b" => 700}}) }

      it "drops the key from the marker though nothing arms, so it arms when it comes back at the amount it had" do
        expect { result }.not_to change { enqueued_count }
        expect(marker).to eq({overflow: {other_key => {"wallet_b" => 700}}})

        split[wallet_a][subscription.id][period] = {"#{billable_metric.id}/wallet_a" => 1000}
        split[wallet_b][subscription.id][period] = {"#{billable_metric.id}/wallet_a" => 500}

        expect { described_class.call(customer:) }.to change { enqueued_count }.by(1)
      end
    end

    context "when a key held only by the skip entry stops overflowing" do
      let(:other_key) { [subscription.id, "2026-10-01T00:00:00Z", billable_metric.id, "wallet_a"] }

      before { WalletStamps::Readjustments::Marker.write_skip(customer, overflow: {key => {"wallet_b" => 500}, other_key => {"wallet_b" => 700}}) }

      it "drops it from the skip entry, the key that still overflows being unchanged" do
        expect { result }.not_to change { enqueued_count }
        expect(skipped).to eq({overflow: {key => {"wallet_b" => 500}}})
      end
    end

    context "when the marker holds another key" do
      before { WalletStamps::Readjustments::Marker.write(customer, overflow: {[subscription.id, period, billable_metric.id, "wallet_z"] => {"wallet_b" => 500}}) }

      it "enqueues for the new key" do
        expect { result }.to change { enqueued_count }.by(1)
      end
    end

    context "when the refresh is not armed" do
      let(:options) { {arm: false} }

      it "enqueues nothing, writes no marker and still returns the overflow" do
        expect { result }.not_to change { enqueued_count }
        expect(marker).to eq({})
        expect(result.overflow).to eq({key => {"wallet_b" => 500}})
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
      let!(:other_subscription) { create(:subscription, customer:, organization:, plan: create(:plan, organization:)) }

      before { allow(Rails.logger).to receive(:info) }

      it "enqueues nothing, logs the skip and remembers it apart from the marker, so it logs once" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=several_subscriptions", "customer_id=#{customer.id}")).once
        expect(marker).to eq({})
        expect(skipped[:overflow]).to eq({key => {"wallet_b" => 500}})

        described_class.call(customer:)

        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=several_subscriptions")).once
      end

      context "when the reason goes away and the overflow stays the same" do
        before do
          described_class.call(customer:)
          other_subscription.update!(status: :terminated, terminated_at: Time.current)
        end

        it "asks again once the skip is older than an hour, and arms" do
          expect { described_class.call(customer:) }.not_to change { enqueued_count }

          travel(61.minutes)

          expect { described_class.call(customer:) }.to change { enqueued_count }.by(1)
          expect(skipped).to eq({})
        end

        it "asks again at once when the overflow moves by a unit" do
          split[wallet_b][subscription.id][period]["#{billable_metric.id}/wallet_a"] = 700

          expect { described_class.call(customer:) }.to change { enqueued_count }.by(1)
          expect(skipped).to eq({})
        end
      end
    end

    context "when the metric is not a sum" do
      let(:billable_metric) { create(:max_billable_metric, organization:, field_name: "tokens") }

      before { allow(Rails.logger).to receive(:info) }

      it "enqueues nothing and logs the skip with the metric and the charge" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=metric_not_supported", "billable_metric_id=#{billable_metric.id}", "charge_id=#{charge.id}")).once
      end
    end

    context "when one metric can be planned and another cannot" do
      let(:max_metric) { create(:max_billable_metric, organization:, field_name: "tokens") }
      let(:max_charge) { create(:standard_charge, organization:, plan:, billable_metric: max_metric, properties: {amount: "1"}) }
      let(:split) do
        {
          wallet_a => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => 1000, "#{max_metric.id}/wallet_a" => 1000}}},
          wallet_b => {subscription.id => {period => {"#{billable_metric.id}/wallet_a" => overflow, "#{max_metric.id}/wallet_a" => overflow}}}
        }
      end

      before do
        max_charge
        allow(Rails.logger).to receive(:info)
      end

      it "arms once for the one that can, and logs the skip of the other with its charge" do
        expect { result }.to change { enqueued_count }.by(1)
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=metric_not_supported", "billable_metric_id=#{max_metric.id}", "charge_id=#{max_charge.id}")).once
      end
    end

    context "when the charge of the metric was discarded" do
      before do
        charge.discard!
        allow(Rails.logger).to receive(:info)
      end

      it "skips it as having no charge, not as having several" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=no_charge_on_metric", "billable_metric_id=#{billable_metric.id}")).once
      end
    end

    context "when a progressive billing invoice of the period exists" do
      let(:invoice) { create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing) }

      before do
        Invoices::CreateInvoiceSubscriptionService.call!(invoice:, subscriptions: [subscription], timestamp: Time.current.to_i, invoicing_reason: :progressive_billing)
        allow(Rails.logger).to receive(:info)
      end

      it "arms nothing, logs the skip once and records the overflow, so a move of it does not run a refresh to skip again" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=progressive_invoice_in_period", "invoice_id=#{invoice.id}", "charge_id=#{charge.id}")).once
        expect(skipped[:overflow]).to eq({key => {"wallet_b" => 500}})
        expect(marker).to eq({})
      end
    end

    context "when a run found the billed set of the expiration invoice of the period not adding up" do
      let(:expiration_invoice) { create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing, progressive_billing_trigger: :wallet_expiration) }

      def bill(invoice, cut_at)
        Invoices::CreateInvoiceSubscriptionService.call!(invoice:, subscriptions: [subscription], timestamp: Time.current.to_i, invoicing_reason: :progressive_billing)
        create(
          :charge_fee, invoice:, subscription:, charge:, organization:, units: 5,
          grouped_by: {"target_wallet_code" => "wallet_a"},
          properties: {"charges_to_datetime" => cut_at.iso8601(3), "timestamp" => (cut_at + 1.minute).iso8601(3)}
        )
      end

      before do
        bill(expiration_invoice, Time.zone.parse("2026-12-14 10:00:05"))
        WalletStamps::Readjustments::Marker.write_unproven(customer, {[subscription.id, period, billable_metric.id] => expiration_invoice.id})
        allow(Rails.logger).to receive(:info)
      end

      it "arms nothing, hour after hour, as long as the invoice is the same" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=billed_units_mismatch", "invoice_id=#{expiration_invoice.id}", "charge_id=#{charge.id}")).once
        expect(skipped[:overflow]).to eq({key => {"wallet_b" => 500}})

        travel(61.minutes)

        expect { described_class.call(customer:) }.not_to change { enqueued_count }
        expect(skipped[:overflow]).to eq({key => {"wallet_b" => 500}})
      end

      it "arms once a different invoice is the period's, to prove it again" do
        result
        travel(61.minutes)
        bill(create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing, progressive_billing_trigger: :wallet_expiration), Time.zone.parse("2026-12-14 10:30:00"))

        expect { described_class.call(customer:) }.to change { enqueued_count }.by(1)
      end
    end

    context "when the period is a draft whose invoice has coupons" do
      let(:period) { "2026-10-01T00:00:00Z" }
      let(:draft) { create(:invoice, :draft, customer:, organization:, coupons_amount_cents: 100) }

      before do
        create(:invoice_subscription, invoice: draft, subscription:, organization:, charges_from_datetime: Time.zone.parse("2026-10-01"), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59"))
        allow(Rails.logger).to receive(:info)
      end

      it "arms nothing and logs the skip" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=draft_with_coupons", "invoice_id=#{draft.id}")).once
      end
    end

    context "when the period is a draft without coupons" do
      let(:period) { "2026-10-01T00:00:00Z" }

      before do
        create(:invoice_subscription, invoice: create(:invoice, :draft, customer:, organization:), subscription:, organization:, charges_from_datetime: Time.zone.parse("2026-10-01"), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59"))
      end

      it "arms" do
        expect { result }.to change { enqueued_count }.by(1)
      end
    end

    context "when the period is neither the open one nor a draft" do
      let(:period) { "2026-10-01T00:00:00Z" }

      before { allow(Rails.logger).to receive(:info) }

      it "arms nothing and logs the skip" do
        expect { result }.not_to change { enqueued_count }
        expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=period_not_open", "period_start=#{period}")).once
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
    before do
      WalletStamps::Readjustments::Marker.write(customer, overflow: {key => {"wallet_b" => 500}})
      WalletStamps::Readjustments::Marker.write_skip(customer, overflow: {key => {"wallet_b" => 500}})
    end

    it "clears the marker and the skip, so an overflow that comes back arms again" do
      split[wallet_b] = {}

      result

      expect(marker).to eq({})
      expect(skipped).to eq({})
    end
  end
end
