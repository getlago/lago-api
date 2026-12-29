# frozen_string_literal: true

require "rails_helper"

describe V2::ContractWalletConsumptionSerializer do
  subject(:payload) { described_class.new(loaded_consumption).serialize }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD") }
  let_it_be(:top_up) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet) }
  let_it_be(:invoice_application) do
    create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet)
  end

  let(:consumption) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: invoice_application,
      credit_amount_cents: 3_025, created_at: Time.zone.parse("2026-10-03 10:00:00"), updated_at: Time.zone.parse("2026-10-03 10:00:00"))
  end
  let(:loaded_consumption) { CatalogWalletConsumption.preload(described_class::PRELOADS).find(consumption.id) }

  let(:invoice_payload) do
    {
      lago_id: consumption.id,
      lago_wallet_id: contract_wallet.id,
      wallet_code: "ai_credits",
      lago_inbound_wallet_transaction_id: top_up.id,
      lago_outbound_wallet_transaction_id: invoice_application.id,
      lago_fee_id: consumption.fee_id,
      lago_invoice_id: invoice_application.invoice_id,
      currency: "USD",
      credit_amount_cents: 3_025,
      credit_amount: "30.25",
      created_at: "2026-10-03T10:00:00Z",
      updated_at: "2026-10-03T10:00:00Z"
    }
  end

  it "serializes the entry that paid, the debit it funded and the fee" do
    expect(payload).to eq(invoice_payload)
  end

  context "with a void" do
    let(:void) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, direction: "outbound", reason: "void",
        purchase_amount_cents: nil, remaining_credit_amount_cents: nil)
    end
    let(:consumption) do
      create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: void, fee: nil,
        credit_amount_cents: 1_000, created_at: Time.zone.parse("2026-10-03 10:00:00"), updated_at: Time.zone.parse("2026-10-03 10:00:00"))
    end

    it "renders no fee and no invoice" do
      expect(payload).to eq(
        invoice_payload.merge(
          lago_outbound_wallet_transaction_id: void.id, lago_fee_id: nil, lago_invoice_id: nil, credit_amount_cents: 1_000,
          credit_amount: "10.00"
        )
      )
    end
  end
end
