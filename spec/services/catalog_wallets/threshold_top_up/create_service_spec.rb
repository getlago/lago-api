# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::ThresholdTopUp::CreateService do
  subject(:result) { described_class.call(wallet:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract_traits) { [] }
  let(:contract) { create(:contract, *contract_traits, organization:, customer:, started_at: 1.month.ago) }
  let(:ongoing_balance_cents) { 2_500 }
  let(:last_ongoing_balance_sync_at) { 10.minutes.ago }
  let(:wallet) do
    create(
      :catalog_wallet,
      organization:,
      customer:,
      contract:,
      balance_cents: 9_000,
      ongoing_balance_cents:,
      last_ongoing_balance_sync_at:
    )
  end
  let(:purchase_amount_cents) { 5_500 }
  let(:allocation_attributes) { {} }
  let(:credit_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      :ongoing_balance,
      organization:,
      catalog_wallet: wallet,
      threshold_amount_cents: 3_000,
      credit_amount_cents: 7_000,
      purchase_amount_cents:,
      priority: 12,
      invoice_requires_successful_payment: false,
      **allocation_attributes
    )
  end

  before do
    travel_to(Time.zone.parse("2027-01-10 12:00:00"))
    credit_allocation
  end

  shared_examples "a skipped top-up" do
    it "creates no entry" do
      expect { result }.not_to change(CatalogWalletTransaction, :count)

      expect(result).to be_success
      expect(result.wallet_transaction).to be_nil
    end
  end

  it "creates an automatic entry from the credit allocation, settled once its invoice is finalized" do
    expect(result).to be_success
    expect(result.wallet_transaction).to have_attributes(
      catalog_wallet_id: wallet.id,
      organization_id: organization.id,
      direction: "inbound",
      status: "settled",
      settled_at: Time.current,
      reason: "credit_allocation",
      allocation_type: "ongoing_balance",
      credit_allocation_id: credit_allocation.id,
      credit_amount_cents: 7_000,
      purchase_amount_cents: 5_500,
      priority: 12,
      invoice_requires_successful_payment: false,
      remaining_credit_amount_cents: 7_000
    )
  end

  it "finalizes a credit purchase invoice for the entry" do
    expect { result }.to change(Invoice, :count).by(1)

    expect(result.wallet_transaction.invoice).to have_attributes(
      invoice_type: "credit_purchase",
      status: "finalized",
      total_amount_cents: 5_500
    )
  end

  it "raises the balance by the credit" do
    expect { result }.to change { wallet.reload.balance_cents }.from(9_000).to(16_000)
  end

  context "with a credit allocation that waits for payment" do
    let(:allocation_attributes) { {invoice_requires_successful_payment: true} }

    it "creates a pending entry that copies the payment setting" do
      expect(result.wallet_transaction).to have_attributes(
        status: "pending",
        invoice_requires_successful_payment: true,
        remaining_credit_amount_cents: 0
      )
    end

    it "opens a credit purchase invoice for the entry" do
      expect(result.wallet_transaction.invoice).to have_attributes(
        invoice_type: "credit_purchase",
        status: "open",
        total_amount_cents: 5_500
      )
    end

    it "leaves the balance untouched" do
      expect { result }.not_to change { wallet.reload.balance_cents }.from(9_000)
    end
  end

  context "with a free credit allocation" do
    let(:purchase_amount_cents) { 0 }

    it "settles the entry at once" do
      expect(result).to be_success
      expect(result.wallet_transaction).to have_attributes(
        status: "settled",
        settled_at: Time.current,
        purchase_amount_cents: 0,
        remaining_credit_amount_cents: 7_000,
        invoice_id: nil
      )
    end

    it "opens no invoice" do
      expect { result }.not_to change(Invoice, :count)
    end

    it "raises the balance by the credit" do
      expect { result }.to change { wallet.reload.balance_cents }.from(9_000).to(16_000)
    end
  end

  context "with a terminated contract" do
    let(:contract_traits) { [:terminated] }

    it_behaves_like "a skipped top-up"
  end

  context "with a discarded credit allocation" do
    let(:allocation_attributes) { {deleted_at: Time.current} }

    it_behaves_like "a skipped top-up"
  end

  context "with an ongoing balance above the threshold" do
    let(:ongoing_balance_cents) { 3_001 }

    it_behaves_like "a skipped top-up"
  end

  context "with a pending explicit top-up lifting the balance above the threshold" do
    before { create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 900) }

    it_behaves_like "a skipped top-up"
  end

  context "with a pending automatic top-up" do
    before do
      create(:catalog_wallet_transaction, :ongoing_balance, :pending, organization:, catalog_wallet: wallet, credit_allocation:)
    end

    it_behaves_like "a skipped top-up"

    context "with a check that still finds the wallet due" do
      before do
        allow(CatalogWallets::ThresholdTopUp::Eligibility).to receive(:new).and_wrap_original do |original, **kwargs|
          original.call(**kwargs).tap { allow(it).to receive(:due?).and_return(true) }
        end
      end

      it "keeps the one pending automatic entry" do
        expect(result).to be_success
        expect(result.wallet_transaction).to be_nil
        expect(wallet.transactions.pending.allocation_type_ongoing_balance.count).to eq(1)
      end
    end
  end

  context "with an inbound entry settled on another wallet of the contract" do
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:settled_at) { Time.current }

    before { create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet, settled_at:) }

    it "raises a refresh pending error without creating an entry" do
      expect { result }
        .to raise_error(described_class::RefreshPendingError)
        .and not_change(CatalogWalletTransaction, :count)
    end

    context "with the settlement before the last sync" do
      let(:settled_at) { 20.minutes.ago }

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end

    context "with the settlement at the last sync" do
      let(:settled_at) { last_ongoing_balance_sync_at }

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end
  end

  context "with an inbound entry settled on this wallet since the last sync" do
    before { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 100) }

    it "raises a refresh pending error" do
      expect { result }.to raise_error(described_class::RefreshPendingError)
    end
  end

  context "with an outbound entry settled since the last sync" do
    before do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: wallet, credit_amount_cents: 100)
    end

    it "creates the entry" do
      expect { result }.to change(CatalogWalletTransaction, :count).by(1)
    end
  end

  context "with an inbound entry settled since the last sync on a wallet of another contract" do
    let(:other_contract) { create(:contract, organization:, customer:, started_at: 1.month.ago) }
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract: other_contract) }

    before { create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet) }

    it "creates the entry" do
      expect { result }.to change(CatalogWalletTransaction, :count).by(1)
    end
  end

  context "when the customer lock is busy" do
    before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

    it "returns a lock acquisition failure" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
    end
  end

  context "when the purchase builder fails" do
    let(:builder_result) { Invoices::CreateCreditPurchaseService::Result.new.forbidden_failure!(code: "wallet_transaction_not_pending") }

    before { allow(Invoices::CreateCreditPurchaseService).to receive(:call).and_return(builder_result) }

    it "returns its failure without keeping the entry" do
      expect { result }.not_to change(CatalogWalletTransaction, :count)

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("wallet_transaction_not_pending")
    end

    context "when the caller holds a transaction" do
      subject(:result) { ApplicationRecord.transaction { described_class.call(wallet:) } }

      it "returns its failure without keeping the entry" do
        expect { result }.not_to change(CatalogWalletTransaction, :count)

        expect(result).to be_failure
      end
    end
  end

  context "when another unique index refuses the write" do
    let(:database_result) { instance_double(PG::Result, error_field: "index_other") }
    let(:database_error) { PG::UniqueViolation.new("duplicate value") }

    before do
      allow(database_error).to receive(:result).and_return(database_result)
      allow(Invoices::CreateCreditPurchaseService).to receive(:call!) do
        raise ActiveRecord::RecordNotUnique.new("duplicate value"), cause: database_error
      end
    end

    it "raises the violation" do
      expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  context "with two top-ups at the same time", transaction: false do
    subject(:outcomes) do
      wallet_id = wallet.id
      barrier = Concurrent::CyclicBarrier.new(2)

      Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            racing_wallet = CatalogWallet.find(wallet_id)
            barrier.wait(5)
            described_class.call(wallet: racing_wallet)
          end
        rescue => e
          e
        end
      end.map(&:value)
    end

    it "tops the wallet up once" do
      outcomes

      expect(wallet.transactions.allocation_type_ongoing_balance.count).to eq(1)
      expect(wallet.reload.balance_cents).to eq(9_000 + 7_000)
    end
  end
end
