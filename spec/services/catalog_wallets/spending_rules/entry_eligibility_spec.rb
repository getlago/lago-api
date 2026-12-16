# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SpendingRules::EntryEligibility do
  subject(:eligible) { described_class.eligible?(entry, fee_input) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:api_calls) { create(:product, organization:) }
  let_it_be(:api_calls_card) { create(:rate_card, organization:, product: api_calls) }

  let(:contract) { build_stubbed(:contract, organization:, customer:) }
  let(:selectors) { [] }
  let(:wallet) { build(:catalog_wallet, organization:, customer:, contract:, selectors:) }
  let(:settled_at) { Time.zone.parse("2026-03-15 10:00:00") }
  let(:entry) { build(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, settled_at:) }

  let(:fee_type) { :product }
  let(:fee_contract) { contract }
  let(:amount_currency) { contract.currency }
  let(:fee) do
    build(
      :fee,
      organization:,
      invoice: nil,
      subscription: nil,
      fee_type:,
      contract: fee_contract,
      amount_currency:,
      invoiceable: api_calls,
      contract_rate_card: build_stubbed(:contract_rate_card, organization:, rate_card: api_calls_card)
    )
  end
  let(:window_started_at) { Time.zone.parse("2026-03-01 00:00:00") }
  let(:fee_input) do
    CatalogWallets::SpendingRules::FeeInput.new(fee:, window_started_at:, ranking_amount: BigDecimal("0"))
  end

  it "lets a settled inbound top-up pay a product fee of its contract" do
    expect(eligible).to be(true)
  end

  describe "matching" do
    context "when the entry is pending" do
      let(:entry) { build(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, settled_at:) }

      it { is_expected.to be(false) }
    end

    context "when the entry failed" do
      let(:entry) { build(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, settled_at:) }

      it { is_expected.to be(false) }
    end

    context "when the entry is outbound" do
      let(:entry) { build(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: wallet, settled_at:) }

      it { is_expected.to be(false) }
    end

    context "when the fee belongs to another contract" do
      let(:fee_contract) { build_stubbed(:contract, organization:, customer:) }

      it { is_expected.to be(false) }
    end

    context "when the fee is in another currency" do
      let(:amount_currency) { "USD" }

      it { is_expected.to be(false) }
    end

    context "when the fee is a credit purchase fee" do
      let(:fee_type) { :credit_purchase }

      it { is_expected.to be(false) }
    end

    context "when the wallet's only selector does not match the fee" do
      let(:selectors) { [build(:catalog_wallet_selector, organization:, selector_type: "fee_type", fee_type: "fixed")] }

      it { is_expected.to be(false) }
    end

    context "when a selector of the wallet matches the fee" do
      let(:selectors) { [build(:catalog_wallet_selector, organization:, selector_type: "fee_type", fee_type: "metered")] }

      it { is_expected.to be(true) }
    end
  end

  describe "settlement time" do
    context "with a top-up settled after the fee's window" do
      let(:settled_at) { Time.zone.parse("2026-04-02 08:00:00") }

      it { is_expected.to be(true) }
    end

    context "with the next cycle's billing_cycle grant" do
      let(:entry) do
        build(
          :catalog_wallet_transaction,
          :billing_cycle_grant,
          organization:,
          catalog_wallet: wallet,
          source_cycle_started_at: Time.zone.parse("2026-04-01 00:00:00"),
          settled_at: Time.zone.parse("2026-04-01 00:17:00")
        )
      end

      it "pays the fee" do
        expect(eligible).to be(true)
      end
    end
  end

  describe "termination rule" do
    context "with a contract terminated on 15 April" do
      let(:contract) do
        build_stubbed(
          :contract,
          :terminated,
          organization:,
          customer:,
          terminated_at: Time.zone.parse("2026-04-15 00:00:00")
        )
      end

      context "when the fee's window started before the termination and ends after it" do
        let(:window_started_at) { Time.zone.parse("2026-04-01 00:00:00") }

        it { is_expected.to be(true) }
      end

      context "when the fee's window started one minute before the termination" do
        let(:window_started_at) { Time.zone.parse("2026-04-14 23:59:00") }

        it { is_expected.to be(true) }
      end

      context "when the fee's window starts at the termination" do
        let(:window_started_at) { Time.zone.parse("2026-04-15 00:00:00") }

        it { is_expected.to be(false) }
      end

      context "without a window, as an invoiced fee" do
        let(:window_started_at) { nil }

        it { is_expected.to be(true) }
      end
    end

    context "with a contract terminated on 15 April after its planned end on 10 April" do
      let(:contract) do
        build_stubbed(
          :contract,
          :terminated,
          organization:,
          customer:,
          ended_at: Time.zone.parse("2026-04-10 00:00:00"),
          terminated_at: Time.zone.parse("2026-04-15 00:00:00")
        )
      end

      context "when the fee's window starts between the planned end and the termination" do
        let(:window_started_at) { Time.zone.parse("2026-04-12 00:00:00") }

        it "stops at the planned end" do
          expect(eligible).to be(false)
        end
      end

      context "when the fee's window started before the planned end" do
        let(:window_started_at) { Time.zone.parse("2026-04-01 00:00:00") }

        it { is_expected.to be(true) }
      end
    end

    context "with an active contract ending on 15 April" do
      let(:contract) { build_stubbed(:contract, organization:, customer:, ended_at: Time.zone.parse("2026-04-15 00:00:00")) }
      let(:window_started_at) { Time.zone.parse("2026-05-01 00:00:00") }

      it { is_expected.to be(true) }
    end
  end

  describe ".covers?" do
    subject(:covers) { described_class.covers?(wallet, fee_input) }

    it "lets an unrestricted wallet of the fee's contract cover it without any entry" do
      expect(covers).to be(true)
    end

    context "when the fee belongs to another contract" do
      let(:fee_contract) { build_stubbed(:contract, organization:, customer:) }

      it { is_expected.to be(false) }
    end

    context "when the fee is in another currency" do
      let(:amount_currency) { "USD" }

      it { is_expected.to be(false) }
    end

    context "when the fee is a credit purchase fee" do
      let(:fee_type) { :credit_purchase }

      it { is_expected.to be(false) }
    end

    context "when the wallet's only selector does not match the fee" do
      let(:selectors) { [build(:catalog_wallet_selector, organization:, selector_type: "fee_type", fee_type: "fixed")] }

      it { is_expected.to be(false) }
    end

    context "with a contract terminated on 15 April" do
      let(:contract) do
        build_stubbed(:contract, :terminated, organization:, customer:, terminated_at: Time.zone.parse("2026-04-15 00:00:00"))
      end
      let(:window_started_at) { Time.zone.parse("2026-04-15 00:00:00") }

      it "does not cover a window starting at the termination" do
        expect(covers).to be(false)
      end
    end
  end
end
