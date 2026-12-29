# frozen_string_literal: true

require "rails_helper"

describe Clock::GrantCreditAllocationsJob, job: true do
  subject(:perform_job) { described_class.perform_now }

  let(:feature_flags) { %w[catalog_wallets] }
  let(:organization) { create(:organization, feature_flags:) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
  let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }

  before do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, next_grant_at: 1.minute.ago)
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [] }

    before { described_class.unlock! }
    after { described_class.unlock! }
  end

  it "enqueues one settle job for a wallet with a due credit allocation" do
    expect { perform_job }.to have_enqueued_job(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id).exactly(1).times
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated, feature_flags:) }

    it "grants nothing" do
      expect { perform_job }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
    end
  end

  context "with several due credit allocations" do
    before do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, next_grant_at: 1.day.ago)
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: other_wallet, next_grant_at: 1.hour.ago)
    end

    it "enqueues one settle job per wallet" do
      perform_job

      expect(CatalogWallets::SettleDueGrantsJob).to have_been_enqueued.with(catalog_wallet.id).exactly(1).times
      expect(CatalogWallets::SettleDueGrantsJob).to have_been_enqueued.with(other_wallet.id).exactly(1).times
    end
  end

  context "with wallets without a due credit allocation" do
    let(:future_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:unscheduled_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:ongoing_balance_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:deleted_allocation_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:discarded_wallet) { create(:catalog_wallet, organization:, customer:, contract:, deleted_at: 1.day.ago) }

    before do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: future_wallet, next_grant_at: 1.day.from_now)
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: unscheduled_wallet, next_grant_at: nil)
      create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: ongoing_balance_wallet,
        next_grant_at: 1.day.ago)
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: deleted_allocation_wallet,
        next_grant_at: 1.day.ago, deleted_at: 1.day.ago)
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: discarded_wallet, next_grant_at: 1.day.ago)
    end

    it "enqueues no settle job for them" do
      perform_job

      expect(CatalogWallets::SettleDueGrantsJob).to have_been_enqueued.with(catalog_wallet.id).exactly(1).times
      [future_wallet, unscheduled_wallet, ongoing_balance_wallet, deleted_allocation_wallet, discarded_wallet].each do |wallet|
        expect(CatalogWallets::SettleDueGrantsJob).not_to have_been_enqueued.with(wallet.id)
      end
    end
  end

  context "with a deleted customer" do
    let(:customer) { create(:customer, organization:, deleted_at: 1.day.ago) }

    it "enqueues no settle job" do
      expect { perform_job }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
    end
  end

  context "with a terminated contract" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it "enqueues a settle job for the wallet" do
      expect { perform_job }.to have_enqueued_job(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id).exactly(1).times
    end
  end

  context "with catalog wallets disabled" do
    let(:feature_flags) { [] }

    it "enqueues a settle job for the wallet" do
      expect { perform_job }.to have_enqueued_job(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id).exactly(1).times
    end
  end
end
