# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::ProcessCatalogWalletAlertsService do
  subject(:result) { evaluate }

  # Lets, not let_it_be: a record created in a before_all is not committed, and the races below need a second connection
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, balance_cents:) }
  let(:balance_cents) { 1_500 }
  let(:previous_value) { 12_000 }
  let(:last_processed_at) { 1.hour.ago }
  let(:alert) do
    create(:catalog_wallet_alert, organization:, catalog_wallet:, alert_type: "balance", code: "low_balance", previous_value:, last_processed_at:)
  end
  let(:thresholds) do
    [
      {code: "low", value: 10_000, notify_on: %w[triggered resolved]},
      {code: "critical", value: 2_000, notify_on: %w[triggered resolved]},
      {code: "empty", value: 0}
    ]
  end

  before do
    thresholds.each { create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: alert, **it) }
  end

  # As a caller runs it: on a wallet it loaded itself
  def evaluate
    described_class.call!(catalog_wallet: CatalogWallet.find(catalog_wallet.id))
  end

  it "sends one alert.triggered listing every line the drop from 120 to 15 crossed, and reports nothing", :sentry do
    freeze_time do
      result

      expect(sentry_events).to be_empty

      triggered = alert.all_triggered_alerts.sole
      expect(triggered).to have_attributes(kind: "triggered", catalog_wallet:, previous_value: 12_000, current_value: 1_500, triggered_at: Time.current)
      expect(triggered.crossed_thresholds).to match_array([
        {"code" => "low", "value" => "10000.0", "recurring" => false},
        {"code" => "critical", "value" => "2000.0", "recurring" => false}
      ])
      expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", triggered)
      expect(alert.reload).to have_attributes(previous_value: 1_500, last_processed_at: Time.current)
    end
  end

  context "when the balance then rises to 50" do
    before do
      evaluate
      catalog_wallet.update!(balance_cents: 5_000)
    end

    it "resolves the 20 line while the 100 line stays in alarm" do
      result

      resolved = alert.all_triggered_alerts.resolved.sole
      expect(resolved).to have_attributes(
        resolution_reason: "recovered", previous_value: 1_500, current_value: 5_000, in_alarm_thresholds: ["low"], fully_resolved: false
      )
      expect(resolved.crossed_thresholds).to eq([{"code" => "critical", "value" => "2000.0", "recurring" => false}])
      expect(SendWebhookJob).to have_been_enqueued.once.with("alert.resolved", resolved)
    end
  end

  context "when the balance dipped below a line and recovered before the run" do
    # From 120 down to 15, then back up to 50, all committed before the run read the wallet
    let(:balance_cents) { 5_000 }

    it "evaluates the balance it reads, as v1 does, so the dip below 20 is not announced" do
      result

      expect(alert.all_triggered_alerts.sole.crossed_thresholds).to eq([{"code" => "low", "value" => "10000.0", "recurring" => false}])
      expect(alert.reload.previous_value).to eq(5_000)
    end
  end

  context "when the balance reaches a line exactly" do
    let(:previous_value) { 2_500 }
    let(:balance_cents) { 2_000 }

    before { evaluate }

    it "triggers it, and stays silent while the balance stays there" do
      result

      expect(alert.all_triggered_alerts.sole.crossed_thresholds).to eq([{"code" => "critical", "value" => "2000.0", "recurring" => false}])
    end
  end

  context "with a recurring step on the ongoing balance" do
    let(:catalog_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, balance_cents: 0, ongoing_balance_cents: -1_000, last_ongoing_balance_sync_at: 1.minute.ago)
    end
    let(:alert) do
      create(:catalog_wallet_alert, organization:, catalog_wallet:, alert_type: "ongoing_balance", code: "overdraft", previous_value: 0, last_processed_at:)
    end
    let(:thresholds) { [{code: "step", value: 1_000, recurring: true}] }

    before do
      evaluate
      catalog_wallet.update!(ongoing_balance_cents: -1_100)
    end

    it "triggers the line reached, and not again a little past it" do
      result

      # From the zero origin, a step of 1000 draws lines at -1000, -2000 and so on
      expect(alert.all_triggered_alerts.sole.crossed_thresholds).to eq([{"code" => "step", "value" => "-1000.0", "recurring" => true}])
    end
  end

  context "when the last evaluation is from an earlier billing period" do
    let(:last_processed_at) { 2.months.ago }

    it "crosses from the value it observed then, with no window reset" do
      result

      # A reset to 0 would turn the drop from 120 to 15 into a rise, which crosses nothing
      expect(alert.all_triggered_alerts.sole.crossed_thresholds.pluck("code")).to match_array(%w[low critical])
      expect(alert.reload.previous_value).to eq(1_500)
    end
  end

  context "when another wallet of the contract has an alert past its lines" do
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:, balance_cents: 0) }
    let(:other_alert) do
      create(:catalog_wallet_alert, organization:, catalog_wallet: other_wallet, previous_value: 5_000, last_processed_at: 1.hour.ago)
    end

    before { create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: other_alert, value: 2_000) }

    it "leaves it alone" do
      result

      expect(other_alert.reload.previous_value).to eq(5_000)
      expect(other_alert.all_triggered_alerts).to be_empty
    end
  end

  context "when the alert has no baseline", :sentry do
    let(:previous_value) { nil }
    let(:last_processed_at) { nil }
    let(:report) do
      ["[alerts] catalog wallet alert without a baseline", :warning, {alert_id: alert.id, catalog_wallet_id: catalog_wallet.id, organization_id: organization.id}]
    end

    before { allow(Rails.logger).to receive(:warn) }

    def reported
      sentry_events.map { [it.message, it.level, it.extra] }
    end

    it "skips it and reports the missed hook, since the wallet holds credit" do
      expect { result }.not_to change { alert.reload.attributes }

      expect(alert.all_triggered_alerts).to be_empty
      expect(Rails.logger).to have_received(:warn).with(
        "[alerts] catalog wallet alert without a baseline alert_id=#{alert.id} catalog_wallet_id=#{catalog_wallet.id} organization_id=#{organization.id}"
      )
      expect(reported).to eq([report])
    end

    context "with another alert that has its baseline" do
      # The alert without a baseline sorts first, so a run that stopped at it would skip the other one
      let(:alert) do
        create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000001", organization:, catalog_wallet:, alert_type: "balance", code: "low_balance", previous_value:, last_processed_at:)
      end
      let(:ongoing_alert) do
        create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000002", organization:, catalog_wallet:, alert_type: "ongoing_balance", code: "low_ongoing", previous_value: 12_000, last_processed_at: 1.hour.ago)
      end

      before { create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: ongoing_alert, value: 2_000) }

      it "still evaluates the other one" do
        result

        expect(ongoing_alert.reload.previous_value).to eq(1_500)
        expect(ongoing_alert.all_triggered_alerts.count).to eq(1)
        expect(reported).to eq([report])
      end
    end

    context "when its baseline is taken while the run evaluates another alert" do
      # The ongoing balance alert sorts first; the credit and the baseline commit before the run reaches this one
      let(:balance_cents) { 0 }
      let(:alert) do
        create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000002", organization:, catalog_wallet:, alert_type: "balance", code: "low_balance", previous_value:, last_processed_at:)
      end
      let(:ongoing_alert) do
        create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000001", organization:, catalog_wallet:, alert_type: "ongoing_balance", code: "low_ongoing", previous_value: 0, last_processed_at: 1.hour.ago)
      end

      before do
        ongoing_alert
        allow(UsageMonitoring::ProcessAlertService).to receive(:call!).and_wrap_original do |original, **args|
          # The baseline lands above the 20 line, so evaluating from it crosses that line at 15
          if args[:alert].id == ongoing_alert.id
            catalog_wallet.update!(balance_cents: 1_500)
            alert.update!(previous_value: 5_000, last_processed_at: Time.current)
          end
          original.call(**args)
        end
      end

      it "evaluates it from that baseline instead of reporting it" do
        result

        expect(reported).to be_empty
        expect(alert.all_triggered_alerts.sole.crossed_thresholds.pluck("code")).to eq(["critical"])
        expect(alert.reload.previous_value).to eq(1_500)
      end
    end

    context "when the wallet is funded after the run loaded it" do
      subject(:result) { described_class.call!(catalog_wallet: loaded_wallet) }

      let(:balance_cents) { 0 }
      let(:loaded_wallet) { CatalogWallet.find(catalog_wallet.id) }

      before do
        # Credits the wallet right after the run's first read: only the read under the lock sees it
        allow(loaded_wallet).to receive(:reload).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs).tap { catalog_wallet.update!(balance_cents: 1_500) }
        end
      end

      it "reports the missed hook on the balance read under the lock" do
        result

        expect(reported).to eq([report])
      end
    end

    context "when the wallet is empty" do
      let(:balance_cents) { 0 }

      it "skips it quietly, since it waits for the first credit" do
        expect { result }.not_to change { alert.reload.attributes }

        expect(alert.all_triggered_alerts).to be_empty
        expect(Rails.logger).not_to have_received(:warn)
        expect(reported).to be_empty
      end

      context "with an ongoing balance alert" do
        let(:alert) do
          create(:catalog_wallet_alert, organization:, catalog_wallet:, alert_type: "ongoing_balance", code: "low_ongoing", previous_value:, last_processed_at:)
        end

        it "reports the missed hook, since an ongoing balance alert starts even at 0" do
          expect { result }.not_to change { alert.reload.attributes }

          expect(reported).to eq([report])
        end
      end
    end
  end

  context "when an alert raises" do
    # The ongoing balance alert is created second with the lower id, so only the id order evaluates it first.
    # Both would cross: the balance and the never synced ongoing balance read 15, under the 20 line.
    let(:alert) do
      create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000002", organization:, catalog_wallet:, alert_type: "balance", code: "low_balance", previous_value:, last_processed_at:)
    end
    let(:ongoing_alert) do
      create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000001", organization:, catalog_wallet:, alert_type: "ongoing_balance", code: "low_ongoing", previous_value: 12_000, last_processed_at: 1.hour.ago)
    end

    before do
      create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: ongoing_alert, value: 2_000)

      allow(UsageMonitoring::ProcessAlertService).to receive(:call!).and_wrap_original do |original, **args|
        raise ActiveRecord::StatementInvalid, "boom" if args[:alert] == failing_alert

        original.call(**args)
      end
    end

    context "when the second one raises" do
      let(:failing_alert) { alert }

      it "keeps the crossing of the alert evaluated before it" do
        expect { result }.to raise_error(ActiveRecord::StatementInvalid)

        expect(ongoing_alert.reload.previous_value).to eq(1_500)
        expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", ongoing_alert.all_triggered_alerts.sole)
        expect(alert.reload.previous_value).to eq(12_000)
        expect(alert.all_triggered_alerts).to be_empty
      end
    end

    context "when the first one raises" do
      let(:failing_alert) { ongoing_alert }

      it "still evaluates the alert after it, then raises the error" do
        expect { result }.to raise_error(ActiveRecord::StatementInvalid)

        expect(alert.reload.previous_value).to eq(1_500)
        expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", alert.all_triggered_alerts.sole)
        expect(ongoing_alert.reload.previous_value).to eq(12_000)
      end
    end
  end

  (Contract::STATUSES.keys - [:active]).each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "evaluates nothing" do
        expect { result }.not_to change { alert.reload.attributes }

        expect(alert.all_triggered_alerts).to be_empty
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end
  end

  context "when the wallet is terminated after the caller loaded it" do
    subject(:result) { described_class.call!(catalog_wallet: loaded_wallet) }

    let(:loaded_wallet) { CatalogWallet.find(catalog_wallet.id) }

    before do
      loaded_wallet
      catalog_wallet.update!(terminated_at: 1.minute.ago)
    end

    it "evaluates nothing" do
      expect { result }.not_to change { alert.reload.attributes }

      expect(alert.all_triggered_alerts).to be_empty
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "with evaluations racing", transaction: false do
    # Keeps the block's transaction open on another connection until released
    def hold
      held = Queue.new
      release = Queue.new
      thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          ApplicationRecord.transaction do
            yield
            held << true
            release.pop(timeout: 10)
          end
        end
      end
      Timeout.timeout(10) { held.pop }
      [thread, release]
    end

    def in_thread(&block)
      Thread.new { ApplicationRecord.connection_pool.with_connection(&block) }
    end

    def release_once_waiting(release, count)
      Timeout.timeout(10) { sleep(0.01) until lock_waits >= count }
    ensure
      release << true
    end

    def join(*threads)
      threads.each { |thread| Timeout.timeout(10) { thread.join } }
    end

    context "when two runs evaluate one crossing" do
      it "records it once" do
        holder, release = hold { UsageMonitoring::CatalogWalletAlert.lock.find(alert.id) }
        runs = Array.new(2) { in_thread { evaluate } }
        release_once_waiting(release, 2)
        join(holder, *runs)

        expect(alert.all_triggered_alerts.count).to eq(1)
        expect(alert.reload.previous_value).to eq(1_500)
      end
    end

    context "when a termination is in flight" do
      let(:alerts_deleted) { Queue.new }
      let(:resume_termination) { Queue.new }

      before do
        # Pauses the termination once it has deleted the alerts, its locks still held
        allow(UsageMonitoring::CatalogWalletAlerts::DeleteAllService).to receive(:call!).and_wrap_original do |original, **args|
          original.call(**args).tap do
            alerts_deleted << true
            resume_termination.pop(timeout: 10)
          end
        end
      end

      it "skips the alerts it deletes and sends nothing for them" do
        termination = in_thread { Contracts::TerminateService.call!(contract: Contract.find(contract.id)) }
        Timeout.timeout(10) { alerts_deleted.pop }
        run = in_thread { evaluate }
        release_once_waiting(resume_termination, 1)
        join(termination, run)

        expect(UsageMonitoring::CatalogWalletTriggeredAlert.where(catalog_wallet_alert_id: alert.id)).to be_empty
        expect(SendWebhookJob).not_to have_been_enqueued.with("alert.triggered", anything)
      end
    end

    context "when the alert is deleted while the evaluation waits for it" do
      # Its id sorts first, so skipping it must not skip the alert after it
      let(:alert) do
        create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000001", organization:, catalog_wallet:, alert_type: "balance", code: "low_balance", previous_value:, last_processed_at:)
      end
      let(:ongoing_alert) do
        create(:catalog_wallet_alert, id: "00000000-0000-4000-8000-000000000002", organization:, catalog_wallet:, alert_type: "ongoing_balance", code: "low_ongoing", previous_value: 12_000, last_processed_at: 1.hour.ago)
      end

      before { create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: ongoing_alert, value: 2_000) }

      it "skips it and evaluates the others" do
        deletion, release = hold { UsageMonitoring::CatalogWalletAlert.where(id: alert.id).delete_all }
        run = in_thread { evaluate }
        release_once_waiting(release, 1)
        join(deletion, run)

        expect(UsageMonitoring::CatalogWalletTriggeredAlert.where(catalog_wallet_alert_id: alert.id)).to be_empty
        expect(ongoing_alert.all_triggered_alerts.count).to eq(1)
      end
    end

    context "when the alert is deleted once its evaluation holds it" do
      let(:deletions) { [] }

      before do
        allow(UsageMonitoring::ProcessAlertService).to receive(:call!).and_wrap_original do |original, **args|
          deletion = in_thread { UsageMonitoring::CatalogWalletAlert.where(id: alert.id).delete_all }
          deletions << deletion
          Timeout.timeout(10) { sleep(0.01) until lock_waits >= 1 || !deletion.alive? }
          original.call(**args)
        end
      end

      it "holds the deletion until the evaluation commits" do
        evaluate
        join(*deletions)

        expect(UsageMonitoring::CatalogWalletTriggeredAlert.where(catalog_wallet_alert_id: alert.id).count).to eq(1)
        expect(UsageMonitoring::CatalogWalletAlert.where(id: alert.id)).to be_empty
      end
    end

    context "when the ledger moves the balance while an evaluation runs" do
      let(:moves) { [] }

      before do
        allow(UsageMonitoring::ProcessAlertService).to receive(:call!).and_wrap_original do |original, **args|
          # As the ledger does: the wallet FOR NO KEY UPDATE, then its balance, while the evaluation holds the wallet
          moves << in_thread do
            ApplicationRecord.transaction { CatalogWallet.lock("FOR NO KEY UPDATE").find(catalog_wallet.id).update!(balance_cents: 1_000) }
          end
          join(moves.last)
          original.call(**args)
        end
      end

      it "does not hold the ledger back" do
        evaluate

        expect(catalog_wallet.reload.balance_cents).to eq(1_000)
      end
    end

    context "when the wallet is deleted while an evaluation runs" do
      # Drained to 0, the wallet can be deleted, and the drop from 120 crosses every line
      let(:balance_cents) { 0 }
      let(:wallet_locked) { Queue.new }
      let(:resume_deletion) { Queue.new }

      before do
        # Pauses the deletion once it holds the wallet, before it deletes the alerts
        allow(UsageMonitoring::CatalogWalletAlerts::DeleteAllService).to receive(:call!).and_wrap_original do |original, **args|
          wallet_locked << true
          resume_deletion.pop(timeout: 10)
          original.call(**args)
        end
      end

      it "lets the deletion finish first, then skips its deleted alert" do
        deletion = in_thread { ContractWallets::DestroyService.call!(contract_wallet: CatalogWallet.find(catalog_wallet.id)) }
        Timeout.timeout(10) { wallet_locked.pop }
        run = in_thread { evaluate }
        begin
          # The run waits for the wallet before it takes the alert, so it never holds what the deletion waits for
          Timeout.timeout(10) { sleep(0.01) until lock_waits >= 1 }
        ensure
          resume_deletion << true
        end
        join(deletion, run)

        expect(CatalogWallet.with_discarded.find(catalog_wallet.id)).to be_discarded
        expect(UsageMonitoring::CatalogWalletTriggeredAlert.where(catalog_wallet_id: catalog_wallet.id)).to be_empty
      end
    end
  end
end
