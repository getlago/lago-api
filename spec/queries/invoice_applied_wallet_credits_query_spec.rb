# frozen_string_literal: true

require "rails_helper"

RSpec.describe InvoiceAppliedWalletCreditsQuery do
  subject(:result) { described_class.call!(invoice:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }

  it "returns no wallet credits without invoice applications" do
    expect(result.applied_wallet_credits).to eq([])
  end

  context "with multiple funding entries and wallets" do
    let(:before_tax_wallet) { create(:catalog_wallet, organization:, customer:, code: "credits", tax_application: :tax_on_purchase) }
    let(:after_tax_wallet) do
      create(:catalog_wallet, organization:, customer:, code: "credits", tax_application: :tax_on_consumption, deleted_at: Time.current)
    end
    let(:before_tax_debit) { create(:catalog_wallet_transaction, :invoice_application, organization:, invoice:, catalog_wallet: before_tax_wallet) }
    let(:after_tax_debit) { create(:catalog_wallet_transaction, :invoice_application, organization:, invoice:, catalog_wallet: after_tax_wallet) }

    before do
      consume(before_tax_debit, 1_000, purchase_amount_cents: 0)
      consume(before_tax_debit, 250, purchase_amount_cents: 0)
      consume(before_tax_debit, 2_000, purchase_amount_cents: 1_500)
      consume(after_tax_debit, 900, purchase_amount_cents: 500)

      other_invoice = create(:invoice, organization:, customer:)
      other_debit = create(:catalog_wallet_transaction, :invoice_application, organization:, invoice: other_invoice, catalog_wallet: before_tax_wallet)
      consume(other_debit, 4_000, purchase_amount_cents: 0)

      void_debit = create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: before_tax_wallet, invoice:, reason: :void)
      consume(void_debit, 500, purchase_amount_cents: 0)
    end

    it "splits actual consumption by funding source and keeps same-code wallets separate" do
      expect(result.applied_wallet_credits.map(&:to_h)).to eq([
        {
          wallet_id: before_tax_wallet.id, code: "credits", tax_application: "tax_on_purchase", currency: "USD",
          purchased_amount_cents: 2_000, total_amount_cents: 1_000 + 250 + 2_000
        },
        {
          wallet_id: after_tax_wallet.id, code: "credits", tax_application: "tax_on_consumption", currency: "USD",
          purchased_amount_cents: 900, total_amount_cents: 900
        }
      ].sort_by { it[:wallet_id] })
    end
  end

  def consume(debit, amount_cents, purchase_amount_cents:)
    funding = create(:catalog_wallet_transaction, organization:, catalog_wallet: debit.catalog_wallet, purchase_amount_cents:)
    create(:catalog_wallet_consumption, organization:, inbound_transaction: funding, outbound_transaction: debit, fee: nil,
      credit_amount_cents: amount_cents)
  end
end
