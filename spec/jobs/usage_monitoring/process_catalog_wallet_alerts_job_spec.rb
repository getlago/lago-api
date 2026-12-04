# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::ProcessCatalogWalletAlertsJob do
  let_it_be(:catalog_wallet) { create(:catalog_wallet) }

  before { allow(UsageMonitoring::ProcessCatalogWalletAlertsService).to receive(:call!) }

  it_behaves_like "a configurable queue", "alerts_high_priority", "SIDEKIQ_ALERTS" do
    let(:arguments) { catalog_wallet }
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [catalog_wallet] }
  end

  describe "queue routing" do
    context "when the organization is targeted for the dedicated queue" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [catalog_wallet.organization_id]) }

      it "routes to the dedicated queue" do
        expect { described_class.perform_later(catalog_wallet) }.to have_enqueued_job(described_class).on_queue("dedicated_alerts")
      end
    end
  end

  context "when premium", :premium do
    it "evaluates the wallet's alerts" do
      described_class.perform_now(catalog_wallet)

      expect(UsageMonitoring::ProcessCatalogWalletAlertsService).to have_received(:call!).with(catalog_wallet:)
    end

    context "with the uniqueness lock in Redis" do
      # Its own wallet: the locks of other examples stay in Redis
      let(:locked_wallet) { create(:catalog_wallet) }

      around do |example|
        ActiveJob::Uniqueness.reset_manager!
        example.run
        ActiveJob::Uniqueness.test_mode!
      end

      context "when the balance changes while a run evaluates" do
        before do
          allow(UsageMonitoring::ProcessCatalogWalletAlertsService).to receive(:call!) { described_class.perform_later(locked_wallet) }
        end

        it "enqueues the run that change asks for" do
          described_class.perform_later(locked_wallet)
          job = ActiveJob::Base.deserialize(enqueued_jobs.last)

          expect { job.perform_now }.to have_enqueued_job(described_class).with(locked_wallet)
          expect(UsageMonitoring::ProcessCatalogWalletAlertsService).to have_received(:call!).with(catalog_wallet: locked_wallet)
        end
      end

      context "when a run fails" do
        before { allow(UsageMonitoring::ProcessCatalogWalletAlertsService).to receive(:call!).and_raise(ActiveRecord::StatementInvalid) }

        it "lets the next change enqueue a run" do
          described_class.perform_later(locked_wallet)
          job = ActiveJob::Base.deserialize(enqueued_jobs.last)

          expect { job.perform_now }.to raise_error(ActiveRecord::StatementInvalid)
          expect { described_class.perform_later(locked_wallet) }.to have_enqueued_job(described_class)
        end
      end
    end

    context "when the wallet is deleted after the dispatch" do
      let(:deleted_wallet) { create(:catalog_wallet) }

      before do
        allow(UsageMonitoring::ProcessCatalogWalletAlertsService).to receive(:call!).and_call_original
        # Past its 100 line at 0: it would trigger if it were still there
        alert = create(:catalog_wallet_alert, organization: deleted_wallet.organization, catalog_wallet: deleted_wallet, previous_value: 12_000)
        create(:catalog_wallet_alert_threshold, organization: deleted_wallet.organization, catalog_wallet_alert: alert, value: 10_000)
      end

      # GlobalID loads records past their default scope, so the run still finds the wallet, whose alerts are gone
      it "runs and evaluates nothing" do
        described_class.perform_later(deleted_wallet)
        ContractWallets::DestroyService.call!(contract_wallet: CatalogWallet.find(deleted_wallet.id))

        expect { perform_enqueued_jobs }.not_to raise_error
        expect(UsageMonitoring::CatalogWalletTriggeredAlert.where(catalog_wallet_id: deleted_wallet.id)).to be_empty
      end
    end
  end

  context "when freemium" do
    it "evaluates nothing" do
      described_class.perform_now(catalog_wallet)

      expect(UsageMonitoring::ProcessCatalogWalletAlertsService).not_to have_received(:call!)
    end
  end
end
