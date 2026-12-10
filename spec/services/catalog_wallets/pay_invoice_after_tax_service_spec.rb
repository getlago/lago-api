# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::PayInvoiceAfterTaxService do
  subject(:result) { described_class.call(invoice:, fee_inputs:) }

  let_it_be(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:product) { create(:product, organization:) }
  let_it_be(:cards) do
    %w[api_calls support].index_with do |code|
      create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, product:, code:))
    end
  end
  let_it_be(:rates) { cards.transform_values { |card| create(:rate_card_rate, organization:, rate_card: card.rate_card) } }

  let(:window_ended_at) { Time.zone.parse("2026-04-01T00:00:00Z") }
  let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: (120 + 30) + (30 + 6), taxes_amount_cents: 30 + 6) }
  let(:api_calls_fee) { create_fee("api_calls", amount: 120, tax: 30) }
  let(:support_fee) { create_fee("support", amount: 30, tax: 6) }
  let(:fee_inputs) do
    [api_calls_fee, support_fee].map do |fee|
      CatalogWallets::SpendingRules::FeeInput.new(
        fee:, window_started_at: window_ended_at - 1.month, window_ended_at:, ranking_amount: BigDecimal("0")
      )
    end
  end
  let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: credit) }
  let(:credit) { 500 }
  let(:entry) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: credit,
      settled_at: Time.zone.parse("2026-03-10T00:00:00Z"))
  end

  before { entry }

  def create_fee(code, amount:, tax:)
    create(
      :fee,
      organization:,
      invoice:,
      subscription: nil,
      fee_type: :product,
      invoiceable: product,
      contract:,
      contract_rate_card: cards.fetch(code),
      rate_card_rate: rates.fetch(code),
      amount_cents: amount,
      precise_amount_cents: amount,
      amount_currency: "EUR",
      taxes_amount_cents: tax,
      taxes_precise_amount_cents: tax,
      properties: {"from_datetime" => "2026-03-01T00:00:00Z"}
    )
  end

  it "pays each fee after tax from the wallet's entries" do
    expect(result).to be_success
    expect(result.prepaid_credit_amount_cents).to eq(150 + 36) # both fees with their tax
    expect(api_calls_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(120 + 30)
    expect(support_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(30 + 6)
    expect(invoice).to have_attributes(prepaid_credit_after_tax_amount_cents: 186, total_amount_cents: 186 - 186)
  end

  it "debits the wallet once through the ledger" do
    expect(result.wallet_transactions).to contain_exactly(
      have_attributes(catalog_wallet_id: wallet.id, direction: "outbound", reason: "invoice_application", invoice_id: invoice.id, credit_amount_cents: 186)
    )
    expect(wallet.reload.balance_cents).to eq(500 - 186)
    expect(entry.reload.remaining_credit_amount_cents).to eq(500 - 186)
  end

  context "when the wallet holds less than the invoice" do
    let(:credit) { 100 }

    it "pays the highest fee first and leaves the rest to pay" do
      expect(result.prepaid_credit_amount_cents).to eq(100)
      expect(api_calls_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(100) # 150 due, all 100 of credit
      expect(support_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(0)
      expect(invoice.total_amount_cents).to eq(186 - 100)
    end
  end

  context "when the finalization is retried" do
    before do
      described_class.call(invoice:, fee_inputs:)
      invoice.total_amount_cents = 186
    end

    it "replays the first debit and debits nothing more" do
      expect(result.prepaid_credit_amount_cents).to eq(186)
      expect(invoice.total_amount_cents).to eq(0)
      expect(wallet.transactions.outbound.count).to eq(1)
      expect(wallet.reload.balance_cents).to eq(500 - 186)
    end
  end

  context "with a wallet that pays before tax" do
    let(:wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: credit, tax_application: "tax_on_purchase")
    end

    it "leaves the invoice to the other stage" do
      expect(result.prepaid_credit_amount_cents).to eq(0)
      expect(invoice.total_amount_cents).to eq(186)
      expect(wallet.reload.balance_cents).to eq(500)
    end
  end

  context "when contract wallets are off for the organization" do
    before { allow(invoice.organization).to receive(:catalog_wallets_enabled?).and_return(false) }

    it "pays nothing" do
      expect(result.prepaid_credit_amount_cents).to eq(0)
      expect(result.wallet_transactions).to eq([])
      expect(wallet.reload.balance_cents).to eq(500)
    end
  end

  context "when the invoice has nothing left to pay" do
    let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: 0) }

    it "pays nothing" do
      expect(result.prepaid_credit_amount_cents).to eq(0)
      expect(wallet.reload.balance_cents).to eq(500)
    end
  end
end
