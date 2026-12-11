# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SpendingRules::Walk do
  subject(:walk) { described_class.call(entries_by_wallet:, dues:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:product) { create(:product, organization:) }
  let_it_be(:rate_card) { create(:rate_card, organization:, product:) }

  let(:contract) { build_stubbed(:contract, organization:, customer:) }
  let(:march_start) { Time.zone.parse("2026-03-01 00:00:00") }

  let(:wallet) { build_wallet }
  let(:second_wallet) { build_wallet }

  let(:support) { build_fee }
  let(:api_eu) { build_fee }
  let(:api_us) { build_fee }
  let(:api_apac) { build_fee }
  let(:api_calls) { build_fee }
  let(:platform) { build_fee }

  let(:top_up) { build_entry(wallet, 200) }

  let(:labels) do
    {
      support => "Support", api_eu => "API EU", api_us => "API US", api_apac => "API APAC",
      api_calls => "API calls", platform => "Platform"
    }.merge(entry_labels).compare_by_identity
  end
  let(:entry_labels) { {top_up => "top-up"} }

  let(:entries_by_wallet) { {wallet => [top_up]} }
  let(:dues) { {input(support) => 100, input(api_eu) => 70, input(api_us) => 60, input(api_apac) => 50} }

  def build_wallet(selectors: [])
    build(:catalog_wallet, organization:, customer:, contract:, selectors:)
  end

  def build_fee(invoice: nil, rate_card: self.rate_card)
    build(
      :fee,
      organization:,
      invoice:,
      subscription: nil,
      fee_type: :product,
      contract:,
      invoiceable: product,
      contract_rate_card: build_stubbed(:contract_rate_card, organization:, rate_card:)
    )
  end

  def build_entry(catalog_wallet, cents, *traits, remaining: cents, settled_at: Time.zone.parse("2026-03-10 00:00:00"), **attributes)
    build(
      :catalog_wallet_transaction,
      *traits,
      organization:,
      catalog_wallet:,
      credit_amount_cents: cents,
      remaining_credit_amount_cents: remaining,
      settled_at:,
      **attributes
    )
  end

  def input(fee)
    CatalogWallets::SpendingRules::FeeInput.new(fee:, window_started_at: march_start, ranking_amount: BigDecimal("0"))
  end

  def rows
    walk.wallet_spends.flat_map do |spend|
      spend.consumptions.map do |row|
        [labels.fetch(row[:inbound_transaction]), labels.fetch(row[:fee]), row[:credit_amount_cents]]
      end
    end
  end

  def unpaid
    walk.unpaid_cents_by_fee.to_h { |fee, cents| [labels.fetch(fee), cents] }
  end

  context "with one unrestricted wallet of 200 over four fees" do
    it "pays the fees in order until the credit runs out" do
      expect(rows).to eq([["top-up", "Support", 100], ["top-up", "API EU", 70], ["top-up", "API US", 30]])
      expect(unpaid).to eq("Support" => 0, "API EU" => 0, "API US" => 30, "API APAC" => 50)
    end

    it "totals the wallet's rows" do
      expect(walk.wallet_spends.map { [it.wallet, it.amount_cents] }).to eq([[wallet, 200]])
    end

    it "gives a positive Integer on every row" do
      expect(walk.wallet_spends.flat_map(&:consumptions).map { it[:credit_amount_cents] })
        .to all(be_a(Integer).and(be_positive))
    end

    it "keys the unpaid amounts on the unsaved fees" do
      expect(walk.unpaid_cents_by_fee.keys).to eq([support, api_eu, api_us, api_apac])
      expect(walk.unpaid_cents_by_fee).to be_compare_by_identity
    end
  end

  context "with a pending entry ordered before a settled top-up" do
    let(:pending) { build_entry(wallet, 400, :pending, settled_at: nil) }
    let(:entry_labels) { {pending => "pending", top_up => "top-up"} }
    let(:entries_by_wallet) { {wallet => [pending, top_up]} }
    let(:dues) { {input(api_calls) => 150} }

    it "skips the pending entry and pays from the top-up" do
      expect(rows).to eq([["top-up", "API calls", 150]])
      expect(unpaid).to eq("API calls" => 0)
    end
  end

  context "with entries the rules refuse" do
    let(:fixed_only_wallet) do
      build_wallet(selectors: [build(:catalog_wallet_selector, organization:, selector_type: "fee_type", fee_type: "fixed")])
    end
    let(:pending) { build_entry(wallet, 200, :pending, settled_at: nil) }
    let(:mismatched) { build_entry(fixed_only_wallet, 200) }
    let(:entry_labels) { {pending => "pending", mismatched => "mismatched"} }
    let(:entries_by_wallet) { {wallet => [pending], fixed_only_wallet => [mismatched]} }
    let(:dues) { {input(support) => 100} }

    it "takes nothing from them" do
      expect(walk.wallet_spends).to be_empty
      expect(unpaid).to eq("Support" => 100)
    end
  end

  context "with one entry shared by two fees" do
    let(:top_up) { build_entry(wallet, 100) }
    let(:dues) { {input(support) => 70, input(api_eu) => 60} }

    it "never gives more than its remaining credit" do
      expect(rows).to eq([["top-up", "Support", 70], ["top-up", "API EU", 30]])
      expect(unpaid).to eq("Support" => 0, "API EU" => 30)
    end
  end

  context "with an entry already spent" do
    let(:spent) { build_entry(wallet, 100, remaining: 0) }
    let(:entry_labels) { {spent => "spent", top_up => "top-up"} }
    let(:entries_by_wallet) { {wallet => [spent, top_up]} }
    let(:dues) { {input(support) => 50} }

    it "takes from the next entry" do
      expect(rows).to eq([["top-up", "Support", 50]])
    end
  end

  context "when the first entry covers the fee" do
    let(:second_top_up) { build_entry(wallet, 200) }
    let(:entry_labels) { {top_up => "first", second_top_up => "second"} }
    let(:entries_by_wallet) { {wallet => [top_up, second_top_up]} }
    let(:dues) { {input(support) => 150, input(api_eu) => 80} }

    it "moves to the next fee" do
      expect(rows).to eq([["first", "Support", 150], ["first", "API EU", 50], ["second", "API EU", 30]])
    end
  end

  context "with a second wallet" do
    let(:top_up) { build_entry(wallet, 50) }
    let(:second_top_up) { build_entry(second_wallet, 100) }
    let(:entry_labels) { {top_up => "W1", second_top_up => "W2"} }
    let(:entries_by_wallet) { {wallet => [top_up], second_wallet => [second_top_up]} }
    let(:dues) { {input(support) => 120} }

    it "pays what the first wallet left" do
      expect(rows).to eq([["W1", "Support", 50], ["W2", "Support", 70]])
      expect(unpaid).to eq("Support" => 0)
    end
  end

  context "with fees on an invoice whose total is below their dues" do
    let(:invoice) { build_stubbed(:invoice, organization:, customer:, total_amount_cents: 150) }
    let(:support) { build_fee(invoice:) }
    let(:api_eu) { build_fee(invoice:) }
    let(:top_up) { build_entry(wallet, 500) }
    let(:dues) { {input(support) => 100, input(api_eu) => 100, input(api_us) => 80} }

    it "pays the invoice's fees up to its total" do
      expect(rows).to eq([["top-up", "Support", 100], ["top-up", "API EU", 50], ["top-up", "API US", 80]])
      expect(unpaid).to eq("Support" => 0, "API EU" => 50, "API US" => 0)
    end

    context "with a second wallet" do
      let(:top_up) { build_entry(wallet, 60) }
      let(:second_top_up) { build_entry(second_wallet, 500) }
      let(:entry_labels) { {top_up => "W1", second_top_up => "W2"} }
      let(:entries_by_wallet) { {wallet => [top_up], second_wallet => [second_top_up]} }

      it "caps the invoice across both wallets" do
        expect(rows).to eq([["W1", "Support", 60], ["W2", "Support", 40], ["W2", "API EU", 50], ["W2", "API US", 80]])
      end
    end

    context "with a fee no wallet can pay" do
      let(:support_product) { build_stubbed(:product, organization:) }
      let(:support_only_wallet) do
        build_wallet(selectors: [build(:catalog_wallet_selector, organization:, selector_type: "product", fee_type: nil, product_id: support_product.id)])
      end
      let(:top_up) { build_entry(support_only_wallet, 500) }
      let(:support) { build_fee(invoice:, rate_card: build_stubbed(:rate_card, organization:, product: support_product)) }
      let(:entries_by_wallet) { {support_only_wallet => [top_up]} }
      let(:dues) { {input(api_eu) => 100, input(support) => 100} }

      it "leaves the invoice total to the fees the wallet pays" do
        expect(rows).to eq([["top-up", "Support", 100]])
        expect(unpaid).to eq("API EU" => 100, "Support" => 0)
      end
    end
  end

  context "with a wallet whose entries pay nothing" do
    let(:spent) { build_entry(wallet, 100, remaining: 0) }
    let(:second_top_up) { build_entry(second_wallet, 100) }
    let(:entry_labels) { {spent => "spent", second_top_up => "W2"} }
    let(:entries_by_wallet) { {wallet => [spent], second_wallet => [second_top_up]} }
    let(:dues) { {input(support) => 60} }

    it "leaves the wallet out" do
      expect(walk.wallet_spends.map(&:wallet)).to eq([second_wallet])
    end
  end

  context "with invoice caps" do
    subject(:walk) { described_class.call(entries_by_wallet:, dues:, invoice_caps:) }

    let(:invoice) { build_stubbed(:invoice, organization:, customer:, total_amount_cents: 150) }
    let(:other_invoice) { build_stubbed(:invoice, organization:, customer:, total_amount_cents: 150) }
    let(:support) { build_fee(invoice:) }
    let(:api_eu) { build_fee(invoice: other_invoice) }
    let(:top_up) { build_entry(wallet, 500) }
    let(:invoice_caps) { {invoice => 72} }
    let(:dues) { {input(support) => 100, input(api_eu) => 100} }

    it "pays a capped invoice up to its cap and another invoice up to its total" do
      expect(rows).to eq([["top-up", "Support", 72], ["top-up", "API EU", 100]])
      expect(unpaid).to eq("Support" => 100 - 72, "API EU" => 0)
    end
  end

  it "leaves the entries unchanged" do
    expect { walk }
      .to not_change(top_up, :remaining_credit_amount_cents).from(200)
      .and not_change(top_up, :changes)
  end
end
