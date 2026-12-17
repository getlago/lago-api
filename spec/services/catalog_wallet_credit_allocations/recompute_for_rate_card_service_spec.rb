# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocations::RecomputeForRateCardService do
  subject(:result) { described_class.call(contract_rate_card:) }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:rate_card) { create(:rate_card, organization:, product:) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "UTC",
      effective_date: Date.new(2026, 3, 15), billing_anchor_date: Date.new(2026, 1, 1))
  end
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
  let(:credit_allocations) { create_list(:catalog_wallet_credit_allocation, 3, organization:, catalog_wallet:, product:) }
  let(:other_credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: create(:product, organization:)) }

  around { |example| travel_to(Time.utc(2026, 4, 15)) { example.run } }

  before do
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1))
    credit_allocations
    other_credit_allocation
    allow(Billing::RateCards::BuildScheduleService).to receive(:call!).and_call_original
  end

  it "grants the allocations on the card's slice from its first cycle, after commit" do
    expect { result }.to have_enqueued_job_after_commit(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id)
    expect(result.credit_allocations).to eq(credit_allocations.sort_by(&:id))
    expect(credit_allocations.map { it.reload.next_grant_at }).to eq([Time.utc(2026, 3, 15)] * 3)
    expect(other_credit_allocation.reload.next_grant_at).to be_nil
    # Its schedule is shared by every allocation of the slice.
    expect(Billing::RateCards::BuildScheduleService).to have_received(:call!).once
  end

  context "when the card starts later" do
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "UTC",
        effective_date: Date.new(2026, 5, 1), billing_anchor_date: Date.new(2026, 1, 1))
    end

    it "sets the grant dates without settling anything yet" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
      expect(credit_allocations.map { it.reload.next_grant_at }).to eq([Time.utc(2026, 5, 1)] * 3)
    end
  end

  context "without catalog wallets" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

    it "leaves the grant dates unset" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
      expect(result.credit_allocations).to eq([])
      expect(credit_allocations.map { it.reload.next_grant_at }).to eq([nil] * 3)
    end
  end
end
