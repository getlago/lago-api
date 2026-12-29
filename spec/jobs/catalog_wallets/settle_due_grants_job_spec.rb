# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SettleDueGrantsJob do
  subject(:settle_job) { described_class }

  let(:catalog_wallet) { create(:catalog_wallet) }

  it_behaves_like "a unique job" do
    let(:job_args) { [catalog_wallet.id] }
  end

  context "with a kept wallet" do
    before { allow(CatalogWallets::SettleDueGrantsService).to receive(:call!) }

    it "settles the wallet's due grants" do
      settle_job.perform_now(catalog_wallet.id)

      expect(CatalogWallets::SettleDueGrantsService).to have_received(:call!).with(catalog_wallet:)
    end
  end

  context "when the organization was deactivated after the job was queued" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }
    let(:customer) { create(:customer, organization:) }
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract: create(:contract, organization:, customer:)) }

    before { allow(CatalogWallets::SettleDueGrantsService).to receive(:call!) }

    it "grants nothing" do
      settle_job.perform_now(catalog_wallet.id)

      expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call!)
    end
  end

  context "with a due billing cycle credit allocation" do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
    let(:product) { create(:product, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, credit_amount_cents: 10_000,
        next_grant_at: Time.utc(2026, 1, 1))
    end

    around { |example| travel_to(Time.utc(2026, 4, 15)) { example.run } }

    before do
      create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.new(2026, 1, 1),
        billing_anchor_date: Date.new(2026, 1, 1))
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1))
      credit_allocation
    end

    it "grants the due cycles until no credit allocation of the wallet is due" do
      settle_job.perform_now(catalog_wallet.id)

      expect(credit_allocation.transactions.order(:source_cycle_started_at).pluck(:source_cycle_started_at, :status))
        .to eq([1, 2, 3, 4].map { [Time.utc(2026, it, 1), "settled"] })
      expect(catalog_wallet.credit_allocations.due_for_grant(Time.current)).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end
  end

  context "when the catalog wallet lock is held" do
    before do
      allow(CatalogWallets::SettleDueGrantsService).to receive(:call!).and_call_original
      allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock)
    end

    it "retries the job instead of dying" do
      expect { settle_job.perform_now(catalog_wallet.id) }.to have_enqueued_job(described_class).with(catalog_wallet.id)
    end
  end

  context "when the service raises a lock acquisition failure" do
    before do
      allow(CatalogWallets::SettleDueGrantsService).to receive(:call!)
        .and_raise(BaseService::LockAcquisitionFailure.new(nil, code: "lock_acquisition_failed", error_message: "Failed to acquire lock"))
    end

    it "retries the job instead of dying" do
      expect { settle_job.perform_now(catalog_wallet.id) }.to have_enqueued_job(described_class).with(catalog_wallet.id)
    end
  end

  context "with a discarded wallet" do
    let(:catalog_wallet) { create(:catalog_wallet, deleted_at: 1.day.ago) }

    before { allow(CatalogWallets::SettleDueGrantsService).to receive(:call!) }

    it "skips the wallet" do
      expect { settle_job.perform_now(catalog_wallet.id) }.not_to raise_error

      expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call!)
    end
  end

  context "with a deleted customer" do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, deleted_at: 1.day.ago) }
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:) }

    before { allow(CatalogWallets::SettleDueGrantsService).to receive(:call!) }

    it "skips the wallet" do
      settle_job.perform_now(catalog_wallet.id)

      expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call!)
    end
  end

  context "with an unknown wallet id" do
    before { allow(CatalogWallets::SettleDueGrantsService).to receive(:call!) }

    it "skips the wallet" do
      expect { settle_job.perform_now(SecureRandom.uuid) }.not_to raise_error

      expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call!)
    end
  end
end
