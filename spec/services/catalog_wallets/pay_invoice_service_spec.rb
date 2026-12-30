# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::PayInvoiceService do
  subject(:result) { described_class.call!(invoice:, tax_application:) }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:customer) { create(:customer, organization:, currency: "EUR") }
  let_it_be(:contract, refind: true) { create(:contract, organization:, customer:) }
  let_it_be(:product) { create(:product, organization:) }
  let_it_be(:cards) do
    %w[api_calls support].index_with do |code|
      create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, product:, code:))
    end
  end
  let_it_be(:rates) { cards.transform_values { |card| create(:rate_card_rate, organization:, rate_card: card.rate_card) } }

  let(:tax_application) { "tax_on_consumption" }
  let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: (120 + 30) + (30 + 6), taxes_amount_cents: 30 + 6) }
  let(:api_calls_fee) { create_fee("api_calls", amount: 120, tax: 30) }
  let(:support_fee) { create_fee("support", amount: 30, tax: 6) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: credit) }
  let(:credit) { 160 }
  let(:entry) { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: credit) }

  before do
    api_calls_fee
    support_fee
    entry
  end

  def create_fee(code, amount:, tax:, from: "2026-03-01T00:00:00Z", event_transaction_id: nil)
    create(:fee, organization:, invoice:, subscription: nil, fee_type: :product, invoiceable: product, contract:,
      contract_rate_card: cards.fetch(code), rate_card_rate: rates.fetch(code), amount_cents: amount, precise_amount_cents: amount,
      taxes_amount_cents: tax, taxes_precise_amount_cents: tax, amount_currency: "EUR",
      properties: {"from_datetime" => from}, pay_in_advance_event_transaction_id: event_transaction_id)
  end

  it "pays the fees after tax, the largest first, through one debit per wallet" do
    expect(result.prepaid_credit_amount_cents).to eq(160)
    expect(invoice.prepaid_credit_after_tax_amount_cents).to eq(160)
    expect(api_calls_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(120 + 30) # paid whole first
    expect(support_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(160 - 150) # what the wallet had left
    expect(wallet.transactions.outbound.sole).to have_attributes(reason: "invoice_application", invoice_id: invoice.id, credit_amount_cents: 160)
    expect(wallet.reload.balance_cents).to eq(0)
    expect(entry.reload.remaining_credit_amount_cents).to eq(0)
  end

  it "leaves the invoice total to the caller, as v1" do
    expect { result }.not_to change { invoice.reload.total_amount_cents }
  end

  context "when finalization is retried" do
    before { described_class.call!(invoice:, tax_application:) }

    it "returns the first payment and debits nothing more" do
      expect { result }.not_to change(CatalogWalletTransaction, :count)
      expect(result.prepaid_credit_amount_cents).to eq(160)
      expect(wallet.reload.balance_cents).to eq(0)
    end

    context "when another wallet of the contract got credit since" do
      let(:second_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 100, priority: 20) }

      before { create(:catalog_wallet_transaction, organization:, catalog_wallet: second_wallet, credit_amount_cents: 100) }

      it "returns the first payment and leaves that wallet alone" do
        expect { result }.not_to change(CatalogWalletTransaction.outbound, :count)
        expect(result.prepaid_credit_amount_cents).to eq(160)
        expect(second_wallet.reload.balance_cents).to eq(100)
      end
    end

    context "when the wallet that paid was terminated and deleted since" do
      before { wallet.update!(terminated_at: Time.current, deleted_at: Time.current) }

      it "still returns the first payment" do
        expect(result.prepaid_credit_amount_cents).to eq(160)
      end
    end
  end

  context "with a second wallet of the contract" do
    let(:credit) { 140 }
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: credit, priority: 10) }
    let(:second_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 100, priority: 20) }

    before { create(:catalog_wallet_transaction, organization:, catalog_wallet: second_wallet, credit_amount_cents: 100) }

    it "debits each wallet once and adds both wallets' payments on each fee" do
      expect(result.prepaid_credit_amount_cents).to eq(140 + 46)
      expect(wallet.transactions.outbound.sole).to have_attributes(invoice_id: invoice.id, credit_amount_cents: 140)
      expect(second_wallet.transactions.outbound.sole).to have_attributes(invoice_id: invoice.id, credit_amount_cents: 186 - 140)
      expect(api_calls_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(140 + 10) # all of the first wallet, then the second
      expect(support_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(30 + 6) # from the second wallet
    end
  end

  context "when the wallet already paid another invoice of the customer" do
    let(:credit) { 300 }
    let(:other_invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: 100) }

    before do
      create(:fee, organization:, invoice: other_invoice, subscription: nil, fee_type: :product, invoiceable: product, contract:,
        contract_rate_card: cards.fetch("api_calls"), rate_card_rate: rates.fetch("api_calls"), amount_cents: 100, precise_amount_cents: 100,
        amount_currency: "EUR", properties: {"from_datetime" => "2026-02-01T00:00:00Z"})
      described_class.call!(invoice: other_invoice, tax_application:)
    end

    it "debits this invoice for what the entry has left" do
      expect(result.prepaid_credit_amount_cents).to eq(150 + 36)
      expect(wallet.transactions.outbound.where(invoice:).sole).to have_attributes(credit_amount_cents: 186)
      expect(entry.reload.remaining_credit_amount_cents).to eq(300 - 100 - 186)
    end
  end

  context "when the contract ended before a fee on the invoice starts" do
    let(:api_calls_fee) { create_fee("api_calls", amount: 120, tax: 30, from: "2026-03-15T00:00:00Z") }

    before { contract.update!(status: :terminated, terminated_at: Time.zone.parse("2026-03-02")) }

    it "pays it, as the invoice holds only what the contract owes" do
      expect(result.prepaid_credit_amount_cents).to eq(160)
      expect(api_calls_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(120 + 30) # Mar 15 fee, after the Mar 2 termination
    end
  end

  context "when the contract ended before an instant fee starts" do
    let(:api_calls_fee) { create_fee("api_calls", amount: 120, tax: 30, from: "2026-03-15T00:00:00Z", event_transaction_id: "after-the-end") }

    before { contract.update!(status: :terminated, terminated_at: Time.zone.parse("2026-03-02")) }

    it "leaves it unpaid, as its event came after the contract's end" do
      expect(result.prepaid_credit_amount_cents).to eq(30 + 6) # the support fee only
      expect(api_calls_fee.reload.precise_wallet_coverage_after_tax_amount_cents).to eq(0)
    end
  end

  context "with a credit purchase fee on the invoice" do
    before do
      create(:fee, organization:, invoice:, subscription: nil, fee_type: :credit_purchase, invoiceable: entry, amount_cents: 500,
        amount_currency: "EUR", properties: {"from_datetime" => "2026-03-01T00:00:00Z"})
    end

    it "pays only the contract's fees" do
      expect(result.prepaid_credit_amount_cents).to eq(160)
      expect(CatalogWalletConsumption.where(outbound_transaction: wallet.transactions.outbound).pluck(:fee_id))
        .to match_array([api_calls_fee.id, support_fee.id])
    end
  end

  context "without a contract wallet" do
    let(:entry) { nil }

    before { allow(Customers::LockService).to receive(:call).and_call_original }

    it "pays nothing and takes no lock" do
      expect(result.prepaid_credit_amount_cents).to eq(0)
      expect(Customers::LockService).not_to have_received(:call)
    end
  end

  context "with a wallet that pays before tax" do
    let(:wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: credit, tax_application: "tax_on_purchase")
    end

    it "leaves it alone" do
      expect(result.prepaid_credit_amount_cents).to eq(0)
      expect(wallet.reload.balance_cents).to eq(160)
    end
  end

  context "with an invoice left with nothing to pay" do
    let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: 0) }

    it "pays nothing" do
      expect(result.prepaid_credit_amount_cents).to eq(0)
      expect(wallet.reload.balance_cents).to eq(160)
    end
  end

  context "without the catalog_wallets flag" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "pays nothing" do
      expect(result.prepaid_credit_amount_cents).to eq(0)
      expect(wallet.reload.balance_cents).to eq(160)
    end
  end

  context "with the before-tax stage" do
    let(:tax_application) { "tax_on_purchase" }

    let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: 0) }
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: credit, tax_application:) }

    it "limits the spendable credits lookup to the invoice's after-tax wallets" do
      statements = capture_sql { result }
      lock = statements.find { it.match?(/FROM "catalog_wallets".*FROM "catalog_wallet_transactions".*FOR NO KEY UPDATE/m) }

      expect(lock).to include('"catalog_wallet_transactions"."catalog_wallet_id" IN (SELECT "catalog_wallets"."id"')
    end

    it "locks credit notes before the wallet for the same customer" do
      scopes = []
      allow(Customers::LockService).to receive(:call).and_wrap_original do |original, **args, &block|
        scopes << args[:scope] if args[:customer_id] == customer.id
        original.call(**args, &block)
      end

      result

      expect(scopes.first(2)).to eq(%i[credit_note catalog_wallet])
    end

    it "pays only the fees before tax even when the invoice has no total" do
      expect(result.prepaid_credit_amount_cents).to eq(120 + 30)
      expect(invoice).to have_attributes(prepaid_credit_before_tax_amount_cents: 120 + 30,
        prepaid_credit_after_tax_amount_cents: 0, prepaid_credit_amount_cents: 0)
      expect(api_calls_fee.reload.precise_wallet_coverage_before_tax_amount_cents).to eq(120)
      expect(support_fee.reload.precise_wallet_coverage_before_tax_amount_cents).to eq(30)
      expect(wallet.reload.balance_cents).to eq(160 - 150)
      expect(entry.reload.remaining_credit_amount_cents).to eq(160 - 150)
    end

    context "with a wallet for each tax stage" do
      let(:credit) { 100 }
      let(:after_tax_wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, currency: "EUR", balance_cents: 100,
          tax_application: "tax_on_consumption", priority: 20)
      end

      it "debits each wallet once and keeps the stages separate on retry" do
        create(:catalog_wallet_transaction, organization:, catalog_wallet: after_tax_wallet, credit_amount_cents: 100)
        expect(result.prepaid_credit_amount_cents).to eq(100)
        expect(after_tax_wallet.reload.balance_cents).to eq(100)
        expect(after_tax_wallet.transactions.outbound).to be_empty

        # Tax applies to the remaining 20 of API calls and all 30 of support.
        api_calls_fee.update!(taxes_amount_cents: 5, taxes_precise_amount_cents: 5)
        invoice.update!(taxes_amount_cents: 5 + 6, total_amount_cents: 20 + 30 + 5 + 6)
        invoice.reload
        2.times do
          payment = described_class.call!(invoice:, tax_application: "tax_on_consumption")
          expect(payment.prepaid_credit_amount_cents).to eq(25 + 36)
        end

        expect(invoice).to have_attributes(prepaid_credit_before_tax_amount_cents: 100, prepaid_credit_after_tax_amount_cents: 25 + 36)
        expect(api_calls_fee.reload).to have_attributes(precise_wallet_coverage_before_tax_amount_cents: 100, precise_wallet_coverage_after_tax_amount_cents: 20 + 5)
        expect(support_fee.reload).to have_attributes(precise_wallet_coverage_before_tax_amount_cents: 0, precise_wallet_coverage_after_tax_amount_cents: 30 + 6)
        expect(wallet.transactions.outbound.sole.credit_amount_cents).to eq(100)
        expect(after_tax_wallet.transactions.outbound.sole.credit_amount_cents).to eq(25 + 36)
        expect(after_tax_wallet.reload.balance_cents).to eq(100 - 25 - 36)
      end
    end

    context "when finalization is retried" do
      before do
        described_class.call!(invoice:, tax_application:)
        invoice.reload
      end

      it "recovers the original coverage without spending the remaining credit" do
        expect { result }.not_to change(CatalogWalletTransaction.outbound, :count)
        expect(result.prepaid_credit_amount_cents).to eq(120 + 30)
        expect(invoice.prepaid_credit_before_tax_amount_cents).to eq(120 + 30)
        expect(wallet.reload.balance_cents).to eq(160 - 150)
      end
    end
  end

  context "with an unknown stage" do
    let(:tax_application) { "unknown" }

    it "rejects the stage" do
      expect { result }.to raise_error(ArgumentError, "Unsupported tax_application: unknown")
    end
  end
end
