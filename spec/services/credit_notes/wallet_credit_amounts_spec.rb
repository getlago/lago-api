# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::WalletCreditAmounts do
  subject(:amounts) { described_class.new(credit_note) }

  context "when the only fee left to credit is untaxed" do
    let(:invoice) do
      create(:invoice, invoice_type: :contract, fees_amount_cents: 90 + 100, prepaid_credit_before_tax_amount_cents: 75,
        sub_total_excluding_taxes_amount_cents: 15 + 100, taxes_amount_cents: 2, total_amount_cents: 15 + 100 + 2)
    end
    let(:taxed_fee) do
      create(:product_fee, invoice:, subscription: nil, amount_cents: 90, precise_amount_cents: 90,
        precise_wallet_coverage_before_tax_amount_cents: 75, taxes_rate: 10, taxes_precise_amount_cents: "1.5", taxes_amount_cents: 2)
    end
    let(:credit_note) do
      build(:credit_note, invoice:, customer: invoice.customer, precise_taxes_amount_cents: "1.23333") # 74 / 90 × 1.5
    end

    before do
      create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
        taxes_rate: 0, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
      # Each 8-cent credit carries 8 / 90 × 1.5 cents of VAT, stored to five decimal places.
      [1, 2].each do |subtotal|
        previous = create(:credit_note, invoice:, customer: invoice.customer, total_amount_cents: subtotal,
          credit_amount_cents: subtotal, taxes_amount_cents: 0, precise_taxes_amount_cents: "0.13333")
        create(:credit_note_item, credit_note: previous, fee: taxed_fee, amount_cents: 8, precise_amount_cents: 8)
      end
      credit_note.items.build(fee: taxed_fee, amount_cents: 90 - 8 - 8, precise_amount_cents: 90 - 8 - 8)
    end

    it "settles all the invoiced VAT on the last taxable credit" do
      # The stored shares sum to 1.49999 cents, but the invoice charged 2 cents.
      expect(amounts.tax).to eq(invoice.taxes_amount_cents)
      expect(amounts.subtotal).to eq(15 - 1 - 2)
    end
  end
end
