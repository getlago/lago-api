# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::ThresholdTopUpService do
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

  it "enqueues the top-up job for the wallet" do
    expect { result }.to have_enqueued_job_after_commit(CatalogWallets::ThresholdTopUp::CreateJob).with(wallet.id)

    expect(result).to be_success
  end

  it "creates no entry" do
    expect { result }.not_to change(CatalogWalletTransaction, :count)
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }

    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::ThresholdTopUp::CreateJob)
    end
  end

  shared_examples "no top-up job" do
    it "enqueues nothing" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::ThresholdTopUp::CreateJob)

      expect(result).to be_success
    end
  end

  context "with an ongoing balance above the threshold" do
    let(:ongoing_balance_cents) { 3_001 }

    it_behaves_like "no top-up job"
  end

  context "with an automatic top-up pending" do
    before do
      create(:catalog_wallet_transaction, :ongoing_balance, :pending, organization:, catalog_wallet: wallet, credit_allocation:, credit_amount_cents: 100)
    end

    it_behaves_like "no top-up job"
  end

  context "with a terminated contract" do
    let(:contract_traits) { [:terminated] }

    it_behaves_like "no top-up job"
  end

  context "with a customer tax error" do
    before { create(:error_detail, owner: customer, organization:, error_code: :tax_error) }

    it_behaves_like "no top-up job"
  end

  context "with a wallet never refreshed" do
    let(:last_ongoing_balance_sync_at) { nil }

    it_behaves_like "no top-up job"
  end

  context "without an ongoing balance credit allocation" do
    let(:credit_allocation) { nil }

    it_behaves_like "no top-up job"
  end
end
