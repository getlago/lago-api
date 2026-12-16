# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::ThresholdTopUp::Eligibility do
  subject(:eligibility) { described_class.new(wallet:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract_traits) { [] }
  let(:ended_at) { nil }
  let(:contract) { create(:contract, *contract_traits, organization:, customer:, started_at: 1.month.ago, ended_at:) }
  let(:ongoing_balance_cents) { 2_500 }
  let(:last_ongoing_balance_sync_at) { 1.hour.ago }
  let(:wallet_attributes) { {} }
  let(:wallet) do
    create(
      :catalog_wallet,
      organization:,
      customer:,
      contract:,
      balance_cents: 9_000,
      ongoing_balance_cents:,
      last_ongoing_balance_sync_at:,
      **wallet_attributes
    )
  end
  let(:threshold_amount_cents) { 3_000 }
  let(:purchase_amount_cents) { 5_500 }
  let(:invoice_requires_successful_payment) { false }
  let(:allocation_attributes) { {} }
  let(:credit_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      :ongoing_balance,
      organization:,
      catalog_wallet: wallet,
      threshold_amount_cents:,
      credit_amount_cents: 7_000,
      purchase_amount_cents:,
      invoice_requires_successful_payment:,
      **allocation_attributes
    )
  end

  before { credit_allocation }

  describe "#credit_allocation" do
    it "returns the wallet's ongoing-balance credit allocation" do
      expect(eligibility.credit_allocation).to eq(credit_allocation)
    end

    context "with only a billing-cycle credit allocation" do
      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet) }

      it "returns nil" do
        expect(eligibility.credit_allocation).to be_nil
      end
    end
  end

  describe "#live?" do
    it "returns true" do
      expect(eligibility.live?).to be(true)
    end

    context "with a terminated contract" do
      let(:contract_traits) { [:terminated] }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a pending contract" do
      let(:contract_traits) { [:pending] }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with an active contract whose end has passed" do
      let(:ended_at) { 1.minute.ago }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with an active contract whose end is ahead" do
      let(:ended_at) { 1.day.from_now }

      it "returns true" do
        expect(eligibility.live?).to be(true)
      end
    end

    context "with a terminated wallet" do
      let(:wallet_attributes) { {terminated_at: 1.minute.ago} }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a discarded wallet" do
      let(:wallet_attributes) { {deleted_at: Time.current} }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a never-refreshed wallet" do
      let(:last_ongoing_balance_sync_at) { nil }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a discarded credit allocation" do
      let(:allocation_attributes) { {deleted_at: Time.current} }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with only a billing-cycle credit allocation" do
      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet) }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end
  end

  describe "#due?" do
    it "returns true below the threshold" do
      expect(eligibility.due?).to be(true)
    end

    context "with an ongoing balance equal to the threshold" do
      let(:ongoing_balance_cents) { 3_000 }

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with an ongoing balance above the threshold" do
      let(:ongoing_balance_cents) { 3_001 }

      it "returns false" do
        expect(eligibility.due?).to be(false)
      end
    end

    context "with a negative ongoing balance" do
      let(:ongoing_balance_cents) { -1_200 }

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a threshold of 0" do
      let(:threshold_amount_cents) { 0 }

      context "with an ongoing balance of 0" do
        let(:ongoing_balance_cents) { 0 }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end
    end

    context "with a pending explicit top-up" do
      let(:pending_credit_amount_cents) { 900 }

      before do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: pending_credit_amount_cents)
      end

      it "returns false when it lifts the balance above the threshold" do
        expect(eligibility.due?).to be(false) # 2_500 + 900 = 3_400 > 3_000
      end

      context "with a credit that keeps the balance at or below the threshold" do
        let(:pending_credit_amount_cents) { 400 }

        it "returns true" do
          expect(eligibility.due?).to be(true) # 2_500 + 400 = 2_900 <= 3_000
        end

        context "with a second pending explicit top-up" do
          before do
            create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 400)
          end

          it "returns false" do
            expect(eligibility.due?).to be(false) # 2_500 + 400 + 400 = 3_300 > 3_000
          end
        end
      end
    end

    context "with a pending explicit top-up on another wallet" do
      let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }

      before do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: other_wallet, credit_amount_cents: 900)
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a failed inbound entry" do
      before do
        create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, credit_amount_cents: 900)
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a pending outbound entry" do
      before do
        create(:catalog_wallet_transaction, :invoice_application, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 900)
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with automatic top-ups that are no longer pending" do
      before do
        create(
          :catalog_wallet_transaction, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:,
          settled_at: 2.hours.ago
        )
        create(
          :catalog_wallet_transaction, :ongoing_balance, :failed, organization:, catalog_wallet: wallet, credit_allocation:,
          failed_at: 2.hours.ago
        )
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a pending automatic top-up" do
      before do
        create(
          :catalog_wallet_transaction,
          :pending,
          :ongoing_balance,
          organization:,
          catalog_wallet: wallet,
          credit_allocation: wallet.credit_allocations.sole,
          credit_amount_cents: 100
        )
      end

      it "returns false" do
        expect(eligibility.due?).to be(false) # 2_500 + 100 = 2_600 would still be due without the pending check
      end
    end
  end
end
