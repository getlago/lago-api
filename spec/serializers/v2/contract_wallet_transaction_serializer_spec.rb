# frozen_string_literal: true

require "rails_helper"

describe V2::ContractWalletTransactionSerializer do
  subject(:payload) { described_class.new(loaded_wallet_transaction, options).serialize }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD") }

  let(:wallet_transaction) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, purchase_amount_cents: 5000,
      credit_amount_cents: 10_000, remaining_credit_amount_cents: 7500, priority: 10, external_id: "top-up-42",
      settled_at: Time.zone.parse("2026-09-30 08:30:00"))
  end
  let(:loaded_wallet_transaction) { CatalogWalletTransaction.preload(described_class::PRELOADS).find(wallet_transaction.id) }
  let(:options) { {} }
  let(:top_up_payload) do
    {
      lago_id: wallet_transaction.id,
      external_id: "top-up-42",
      lago_wallet_id: contract_wallet.id,
      wallet_code: "ai_credits",
      lago_contract_id: contract.id,
      external_contract_id: contract.external_id,
      contract_code: contract.code,
      external_customer_id: customer.external_id,
      lago_invoice_id: nil,
      purchase_order_number: nil,
      lago_credit_allocation_id: nil,
      credit_allocation_code: nil,
      direction: "inbound",
      status: "settled",
      reason: "top_up",
      allocation_type: nil,
      currency: "USD",
      purchase_amount_cents: 5000,
      invoice_requires_successful_payment: nil,
      credit_amount_cents: 10_000,
      credit_amount: "100.00",
      remaining_credit_amount_cents: 7500,
      remaining_credit_amount: "75.00",
      priority: 10,
      settled_at: "2026-09-30T08:30:00Z",
      failed_at: nil,
      created_at: wallet_transaction.created_at.iso8601,
      updated_at: wallet_transaction.updated_at.iso8601
    }
  end

  it "serializes a top-up with its purchase price apart from its credit" do
    expect(payload).to eq(top_up_payload)
  end

  context "when the application sets default money formatting rules" do
    before { allow(Money).to receive(:default_formatting_rules).and_return(no_cents_if_whole: true, sign_positive: true) }

    it "renders the credit amounts with the currency's decimals and no sign" do
      expect(payload).to eq(top_up_payload)
    end
  end

  context "when the top-up was paid before its invoice was finalized" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, purchase_amount_cents: 5000,
        credit_amount_cents: 10_000, remaining_credit_amount_cents: 7500, priority: 10, external_id: "top-up-42",
        settled_at: Time.zone.parse("2026-09-30 08:30:00"), invoice_requires_successful_payment: true)
    end

    it "renders that its invoice requires a successful payment" do
      expect(payload).to eq(top_up_payload.merge(invoice_requires_successful_payment: true))
    end
  end

  context "when the top-up waits for its payment" do
    let(:invoice) { create(:invoice, organization:, customer:) }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: contract_wallet, invoice:,
        purchase_amount_cents: 5000, credit_amount_cents: 10_000, priority: 10, invoice_requires_successful_payment: false)
    end

    it "renders it pending, with its purchase invoice" do
      expect(payload).to eq(
        top_up_payload.merge(
          external_id: nil, lago_invoice_id: invoice.id, status: "pending", invoice_requires_successful_payment: false,
          remaining_credit_amount_cents: 10_000, remaining_credit_amount: "100.00", settled_at: nil
        )
      )
    end
  end

  context "when the purchase invoice is still hidden" do
    let(:invoice) { create(:invoice, :credit_purchase, :open, organization:, customer:) }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: contract_wallet, invoice:,
        purchase_amount_cents: 5000, credit_amount_cents: 10_000, priority: 10, invoice_requires_successful_payment: true)
    end

    it "renders no invoice id" do
      expect(payload).to include(lago_invoice_id: nil, status: "pending")
    end
  end

  context "when the top-up failed" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: contract_wallet, purchase_amount_cents: 5000,
        credit_amount_cents: 10_000, priority: 10, failed_at: Time.zone.parse("2026-10-01 09:00:00"),
        invoice_requires_successful_payment: false)
    end

    it "renders it failed, with the time it failed" do
      expect(payload).to eq(
        top_up_payload.merge(
          external_id: nil, status: "failed", invoice_requires_successful_payment: false, remaining_credit_amount_cents: 10_000,
          remaining_credit_amount: "100.00", settled_at: nil, failed_at: "2026-10-01T09:00:00Z"
        )
      )
    end
  end

  context "when a credit allocation created it" do
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "monthly_allowance", deleted_at:)
    end
    let(:deleted_at) { nil }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet, credit_allocation:,
        credit_amount_cents: 10_000, remaining_credit_amount_cents: 7500, priority: 10,
        settled_at: Time.zone.parse("2026-09-30 08:30:00"))
    end
    let(:grant_payload) do
      top_up_payload.merge(
        external_id: nil,
        lago_credit_allocation_id: credit_allocation.id,
        credit_allocation_code: "monthly_allowance",
        reason: "credit_allocation",
        allocation_type: "billing_cycle",
        purchase_amount_cents: 0,
        invoice_requires_successful_payment: nil
      )
    end

    it "renders the credit allocation and its type" do
      expect(payload).to eq(grant_payload)
    end

    context "when the credit allocation was removed" do
      let(:deleted_at) { Time.current }

      it "still renders it" do
        expect(payload).to eq(grant_payload)
      end
    end
  end

  context "when it is outbound and the invoice is still generating" do
    let(:invoice) { create(:invoice, organization:, customer:, status: :generating) }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet, invoice:,
        credit_amount_cents: 2500, settled_at: Time.zone.parse("2026-09-30 08:30:00"))
    end

    it "renders null purchase and remaining amounts and priority, with the invoice it paid" do
      expect(payload).to eq(
        top_up_payload.merge(
          external_id: nil,
          lago_invoice_id: invoice.id,
          direction: "outbound",
          reason: "invoice_application",
          purchase_amount_cents: nil,
          invoice_requires_successful_payment: nil,
          credit_amount_cents: 2500,
          credit_amount: "25.00",
          remaining_credit_amount_cents: nil,
          remaining_credit_amount: nil,
          priority: nil
        )
      )
    end
  end

  context "when the contract has a purchase order number" do
    let(:po_contract) { create(:contract, organization:, customer:, purchase_order_number: "PO-2026-001") }
    let(:po_wallet) { create(:catalog_wallet, organization:, customer:, contract: po_contract, currency: "USD") }
    let(:wallet_transaction) { create(:catalog_wallet_transaction, organization:, catalog_wallet: po_wallet) }

    it "renders the contract's purchase order number" do
      expect(payload[:purchase_order_number]).to eq("PO-2026-001")
    end
  end

  context "when the entry has no external id" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, purchase_amount_cents: 5000,
        credit_amount_cents: 10_000, remaining_credit_amount_cents: 7500, priority: 10,
        settled_at: Time.zone.parse("2026-09-30 08:30:00"))
    end

    it "renders a null external id" do
      expect(payload).to eq(top_up_payload.merge(external_id: nil))
    end
  end

  [
    ["USD", 10_050, "100.50"],
    ["USD", 123_456_789, "1234567.89"],
    ["JPY", 100, "100"],
    ["KWD", 1250, "1.250"]
  ].each do |currency, credit_amount_cents, credit_amount|
    context "when the wallet is in #{currency} and the entry holds #{credit_amount_cents} cents" do
      let(:contract_wallet) do
        wallet_customer = create(:customer, organization:, currency:)
        create(:catalog_wallet, organization:, customer: wallet_customer, contract: create(:contract, organization:, customer: wallet_customer),
          code: "ai_credits", currency:)
      end
      let(:wallet_transaction) do
        create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: credit_amount_cents)
      end

      it "renders the money in cents and the credits with the currency's exponent" do
        expect(payload).to include(
          currency:, credit_amount_cents:, credit_amount:, remaining_credit_amount_cents: credit_amount_cents, remaining_credit_amount: credit_amount
        )
      end
    end
  end

  context "when the locale formats money with a decimal comma and a dot between thousands" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 123_456_789)
    end

    around do |example|
      I18n.backend.store_translations(:de, number: {currency: {format: {separator: ",", delimiter: "."}}})
      I18n.with_locale(:de) { example.run }
    ensure
      I18n.reload!
    end

    it "still renders the credits with a decimal point and no separator" do
      expect(payload).to include(credit_amount: "1234567.89", remaining_credit_amount: "1234567.89")
    end
  end

  context "when the credit is used up in a currency without subunits" do
    let(:contract_wallet) do
      wallet_customer = create(:customer, organization:, currency: "JPY")
      create(:catalog_wallet, organization:, customer: wallet_customer, contract: create(:contract, organization:, customer: wallet_customer),
        code: "ai_credits", currency: "JPY")
    end
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 1000,
        remaining_credit_amount_cents: 0)
    end

    it "renders a zero remaining credit" do
      expect(payload).to include(credit_amount_cents: 1000, credit_amount: "1000", remaining_credit_amount_cents: 0, remaining_credit_amount: "0")
    end
  end

  context "when the wallet was deleted" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "old_credits", currency: "USD", deleted_at: Time.current)
    end

    it "still renders the wallet" do
      expect(payload).to eq(top_up_payload.merge(wallet_code: "old_credits"))
    end
  end

  context "with the metadata expansion" do
    let(:options) { {includes: %i[metadata]} }

    it "renders a null metadata last" do
      expect(payload).to eq(top_up_payload.merge(metadata: nil))
      expect(payload.keys.last).to eq(:metadata)
    end

    context "when the entry has metadata" do
      before { create(:item_metadata, organization:, owner: wallet_transaction, value: {"po_number" => "PO-42"}) }

      it "renders it" do
        expect(payload).to eq(top_up_payload.merge(metadata: {"po_number" => "PO-42"}))
      end
    end
  end

  context "when the entry has metadata" do
    before { create(:item_metadata, organization:, owner: wallet_transaction, value: {"po_number" => "PO-42"}) }

    it "does not render it unless expanded" do
      expect(payload).to eq(top_up_payload)
    end
  end

  context "with microsecond timestamps" do
    let(:options) { {includes: %i[usec_timestamps]} }

    it "renders the datetimes to the microsecond" do
      expect(payload).to include(
        settled_at: "2026-09-30T08:30:00.000000Z",
        created_at: wallet_transaction.created_at.iso8601(6),
        updated_at: wallet_transaction.updated_at.iso8601(6)
      )
    end
  end
end
