# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::Ledger::ReopenService do
  subject(:result) { described_class.call(wallet_transaction:) }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:wallet) { create(:catalog_wallet, organization:, balance_cents: 5_000) }
  let(:wallet_transaction) do
    create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000, remaining_credit_amount_cents: 0)
  end

  it "puts the failed entry back to pending" do
    expect(result).to be_success
    expect(result.wallet_transaction.reload).to have_attributes(status: "pending", failed_at: nil, settled_at: nil)
  end

  it "leaves the balance as it is and enqueues no refresh" do
    expect { result }
      .to not_change { wallet.reload.balance_cents }.from(5_000)
      .and not_have_enqueued_job(CatalogWallets::RefreshJob)
  end

  context "when the entry is settled" do
    let(:wallet_transaction) { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet) }

    it "changes nothing" do
      expect { result }.not_to change { wallet_transaction.reload.attributes }

      expect(result).to be_success
    end
  end

  context "when another instance of the entry was reopened and settled first" do
    before do
      described_class.call!(wallet_transaction: CatalogWalletTransaction.find(wallet_transaction.id))
      CatalogWallets::Ledger::SettleService.call!(wallet_transaction: CatalogWalletTransaction.find(wallet_transaction.id))
    end

    it "keeps it settled" do
      expect(result).to be_success
      expect(wallet_transaction.reload).to be_settled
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
      expect(wallet_transaction.reload).to be_failed
    end
  end
end
