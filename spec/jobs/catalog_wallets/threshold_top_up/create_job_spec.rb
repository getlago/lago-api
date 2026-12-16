# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::ThresholdTopUp::CreateJob do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, started_at: 1.month.ago) }
  let(:wallet_attributes) { {} }
  let(:wallet) do
    create(
      :catalog_wallet,
      organization:,
      customer:,
      contract:,
      balance_cents: 9_000,
      ongoing_balance_cents: 2_500,
      last_ongoing_balance_sync_at: 10.minutes.ago,
      **wallet_attributes
    )
  end
  let(:credit_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      :ongoing_balance,
      organization:,
      catalog_wallet: wallet,
      threshold_amount_cents: 3_000,
      credit_amount_cents: 7_000,
      purchase_amount_cents: 5_500,
      invoice_requires_successful_payment: false
    )
  end

  before do
    travel_to(Time.zone.parse("2027-01-10 12:00:00"))
    credit_allocation
  end

  describe "queue routing" do
    context "when the wallet's organization is in the dedicated list" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [wallet.organization_id]) }

      it "routes to the dedicated queue" do
        expect(described_class.new(wallet.id).queue_name).to eq("dedicated_wallets")
      end

      context "with a discarded wallet" do
        let(:wallet_attributes) { {deleted_at: Time.current} }

        it "routes to the dedicated queue" do
          expect(described_class.new(wallet.id).queue_name).to eq("dedicated_wallets")
        end
      end
    end

    context "when the wallet's organization is not in the dedicated list" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", ["some-other-org-id"]) }

      it "falls back to low_priority" do
        expect(described_class.new(wallet.id).queue_name).to eq("low_priority")
      end
    end

    it_behaves_like "a configurable queue", "wallets", "SIDEKIQ_WALLETS", "low_priority" do
      let(:arguments) { wallet.id }
    end

    context "when the dedicated list is empty" do
      before do
        stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [])
        allow(CatalogWallet).to receive(:with_discarded).and_call_original
      end

      it "falls back to low_priority without reading the wallet" do
        expect(described_class.new(wallet.id).queue_name).to eq("low_priority")
        expect(CatalogWallet).not_to have_received(:with_discarded)
      end
    end
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [wallet.id] }
    let(:failed_transaction) do
      create(:catalog_wallet_transaction, :ongoing_balance, :failed, organization:, catalog_wallet: wallet, credit_allocation:)
    end

    it "keys the delayed job on the wallet and the failed entry" do
      expect do
        described_class.perform_later(wallet.id)
        described_class.set(wait_until: 1.hour.from_now).perform_later(wallet.id, failed_transaction.id)
      end.to change { enqueued_jobs.count }.by(2) # rubocop:disable RSpec/ExpectChange
    end
  end

  describe "#perform" do
    subject(:perform) { described_class.perform_now(wallet.id) }

    it "creates one automatic entry with a credit purchase invoice" do
      expect { perform }.to change(CatalogWalletTransaction, :count).by(1)

      expect(wallet.transactions.sole).to have_attributes(
        status: "settled",
        allocation_type: "ongoing_balance",
        credit_allocation_id: credit_allocation.id,
        credit_amount_cents: 7_000,
        purchase_amount_cents: 5_500
      )
      expect(wallet.transactions.sole.invoice).to have_attributes(
        invoice_type: "credit_purchase",
        status: "finalized",
        total_amount_cents: 5_500
      )
    end

    it "creates no second entry when run again" do
      perform

      expect { described_class.perform_now(wallet.id) }.not_to change(CatalogWalletTransaction, :count)
    end

    context "with the id of a failed automatic top-up" do
      subject(:perform) { described_class.perform_now(wallet.id, failed_top_up.id) }

      let(:failed_top_up) { create_failed_top_up(failed_at: 2.hours.ago) }

      before { failed_top_up }

      def create_failed_top_up(failed_at:)
        create(:catalog_wallet_transaction, :ongoing_balance, :failed, organization:, catalog_wallet: wallet, credit_allocation:,
          purchase_amount_cents: 5_500, created_at: failed_at - 1.minute, failed_at:)
      end

      it "creates one automatic entry with a credit purchase invoice" do
        expect { perform }.to change(CatalogWalletTransaction, :count).by(1)

        expect(wallet.transactions.settled.sole).to have_attributes(allocation_type: "ongoing_balance", credit_amount_cents: 7_000)
        expect(wallet.transactions.settled.sole.invoice).to have_attributes(invoice_type: "credit_purchase", total_amount_cents: 5_500)
      end

      context "when another automatic top-up failed since" do
        before { create_failed_top_up(failed_at: 61.minutes.ago) }

        it "creates nothing" do
          expect { perform }.not_to change(CatalogWalletTransaction, :count)
        end
      end
    end

    context "with a discarded wallet" do
      let(:wallet_attributes) { {deleted_at: Time.current} }

      before { allow(CatalogWallets::ThresholdTopUp::CreateService).to receive(:call!).and_call_original }

      it "does nothing" do
        expect { perform }.not_to raise_error

        expect(CatalogWallets::ThresholdTopUp::CreateService).not_to have_received(:call!)
        expect(CatalogWalletTransaction.count).to eq(0)
      end
    end

    context "when the purchase builder raises a sequence error" do
      before { allow(Invoices::CreateCreditPurchaseService).to receive(:call!).and_raise(Sequenced::SequenceError) }

      it "rolls the entry back and retries the job" do
        expect { perform }.to have_enqueued_job(described_class).with(wallet.id)

        expect(wallet.transactions.count).to eq(0)
      end

      it "gives up after 15 attempts" do
        assert_performed_jobs(15, only: [described_class]) do
          expect { described_class.perform_later(wallet.id) }.to raise_error(Sequenced::SequenceError)
        end

        expect(wallet.transactions.count).to eq(0)
      end
    end

    context "when the service raises a retryable error" do
      before { allow(CatalogWallets::ThresholdTopUp::CreateService).to receive(:call!).and_raise(error) }

      context "when the lock cannot be acquired" do
        let(:error) { BaseLockService::FailedToAcquireLock.new("customer-1-catalog_wallet") }

        it "retries the job" do
          expect { perform }.to have_enqueued_job(described_class).with(wallet.id)
        end
      end

      context "when the service reports a lock acquisition failure" do
        let(:error) { BaseService::LockAcquisitionFailure.new(BaseResult.new, code: "lock_acquisition_failed", error_message: "busy") }

        it "retries the job" do
          expect { perform }.to have_enqueued_job(described_class).with(wallet.id)
        end
      end

      context "when the database detects a deadlock" do
        let(:error) { ActiveRecord::Deadlocked.new("deadlock detected") }

        it "retries the job" do
          expect { perform }.to have_enqueued_job(described_class).with(wallet.id)
        end
      end

      context "when a settlement is newer than the last refresh" do
        let(:error) { CatalogWallets::ThresholdTopUp::CreateService::RefreshPendingError }

        it "retries the job" do
          expect { perform }.to have_enqueued_job(described_class).with(wallet.id)
        end

        it "gives up after 10 attempts" do
          assert_performed_jobs(10, only: [described_class]) do
            expect { described_class.perform_later(wallet.id) }.to raise_error(error)
          end
        end
      end
    end
  end
end
