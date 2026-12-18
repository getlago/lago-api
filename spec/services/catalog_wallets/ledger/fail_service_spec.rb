# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::Ledger::FailService do
  subject(:result) { described_class.call(wallet_transaction:) }

  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:wallet) { create(:catalog_wallet, organization:, balance_cents: 5_000) }
  let(:credit_allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet) }
  let(:wallet_transaction) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 10_000)
  end

  it "fails the entry" do
    freeze_time do
      expect(result).to be_success
      expect(result.wallet_transaction.reload).to have_attributes(status: "failed", failed_at: Time.current, settled_at: nil)
    end
  end

  it "leaves the balance as it is" do
    expect { result }.not_to change { wallet.reload.balance_cents }.from(5_000)
  end

  it "neither flags the contract nor enqueues its refresh" do
    expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

    expect(wallet.contract.reload.awaiting_wallet_refresh).to be(false)
  end

  context "when the entry already failed" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, failed_at: 2.days.ago)
    end

    it "changes nothing" do
      expect { result }.not_to change { wallet_transaction.reload.failed_at }

      expect(result).to be_success
    end
  end

  context "when the entry is settled" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 5_000)
    end

    it "keeps its credit" do
      expect { result }.not_to change { [wallet.reload.balance_cents, wallet_transaction.reload.status] }.from([5_000, "settled"])

      expect(result).to be_success
    end
  end

  context "when another instance of the entry was settled first" do
    before { CatalogWallets::Ledger::SettleService.call!(wallet_transaction: CatalogWalletTransaction.find(wallet_transaction.id)) }

    it "keeps it settled" do
      expect(result).to be_success
      expect(wallet_transaction.reload).to be_settled
      expect(wallet.reload.balance_cents).to eq(5_000 + 10_000) # balance before + settled credit
    end
  end

  context "when the customer's wallet lock is held" do
    before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

    around do |test|
      with_advisory_lock("customer-#{wallet.customer_id}-catalog_wallet", lock_released_after: 2.seconds) do
        test.run
      end
    end

    it "raises a lock error" do
      expect { result }.to raise_error(BaseLockService::FailedToAcquireLock)
      expect(wallet_transaction.reload).to be_pending
    end
  end

  context "when the entry is an automatic paid top-up" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:, purchase_amount_cents: 6_500)
    end

    before { credit_allocation }

    it "enqueues no top-up check, now or after the pause" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::ThresholdTopUp::CreateJob)
    end

    context "when the previous automatic paid top-up failed too" do
      before do
        create(:catalog_wallet_transaction, :failed, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:,
          purchase_amount_cents: 6_500, created_at: 2.hours.ago, failed_at: 2.hours.ago)
      end

      it "enqueues no top-up check" do
        expect { result }.not_to have_enqueued_job(CatalogWallets::ThresholdTopUp::CreateJob)
      end
    end

    context "when the previous automatic paid top-up was settled" do
      before do
        create(:catalog_wallet_transaction, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:,
          purchase_amount_cents: 6_500, created_at: 2.hours.ago)
      end

      it "enqueues no top-up check" do
        expect { result }.not_to have_enqueued_job(CatalogWallets::ThresholdTopUp::CreateJob)
      end
    end
  end

  context "when the entry is a free automatic top-up" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:, purchase_amount_cents: 0)
    end

    before { credit_allocation }

    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::ThresholdTopUp::CreateJob)
    end
  end

  context "when the entry is an explicit top-up" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, reason: "top_up", purchase_amount_cents: 4_000)
    end

    before { credit_allocation }

    it "enqueues no top-up check, so the wallet waits for its next balance change" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::ThresholdTopUp::CreateJob)
    end
  end
end
