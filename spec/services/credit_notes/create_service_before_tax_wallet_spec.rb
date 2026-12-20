# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::CreateService, :premium do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:) }
  let(:gross) { 100 }
  let(:wallet) { 50 }
  let(:after_tax_wallet) { 0 }
  let(:coupon) { 0 }
  let(:tax) { 0 }
  let(:net) { gross - coupon - wallet }
  let(:invoice) do
    create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :succeeded,
      fees_amount_cents: gross, coupons_amount_cents: coupon, prepaid_credit_before_tax_amount_cents: wallet,
      sub_total_excluding_taxes_amount_cents: net, taxes_amount_cents: tax, sub_total_including_taxes_amount_cents: net + tax,
      prepaid_credit_after_tax_amount_cents: after_tax_wallet, total_amount_cents: net + tax - after_tax_wallet,
      total_paid_amount_cents: net + tax - after_tax_wallet)
  end
  let(:fee) do
    create(:product_fee, invoice:, subscription: nil, amount_cents: gross, precise_amount_cents: gross,
      precise_coupons_amount_cents: coupon, precise_wallet_coverage_before_tax_amount_cents: wallet,
      precise_wallet_coverage_after_tax_amount_cents: after_tax_wallet,
      taxes_amount_cents: tax, taxes_precise_amount_cents: tax)
  end
  let(:items) { [{fee_id: fee.id, amount_cents: 50}] }
  let(:estimate) { CreditNotes::EstimateService.call!(invoice:, items:).credit_note }

  def issue(amount)
    lines = [{fee_id: fee.id, amount_cents: amount}]
    preview = CreditNotes::EstimateService.call!(invoice: invoice.reload, items: lines).credit_note
    described_class.call!(invoice:, items: lines, credit_amount_cents: preview.credit_amount_cents).credit_note
  end

  it "rejects crediting the wallet share, even by one cent" do
    [50, 25 + 1].each do |credit_amount_cents|
      result = described_class.call(invoice:, items:, credit_amount_cents:)
      expect(result.error.messages[:base]).to include("does_not_match_item_amounts")
    end
    expect(invoice.credit_notes).to be_empty
  end

  it "refuses a credit beyond the net balance" do
    issue(50)
    result = described_class.call(invoice: invoice.reload, items:, credit_amount_cents: 26)

    expect(result.error.messages[:base]).to include("higher_than_remaining_invoice_amount")
    expect(invoice.credit_notes.sum(:total_amount_cents)).to eq(25)
  end

  it "allows a credit and a refund to share the uncovered half" do
    note = described_class.call!(invoice:, items:, credit_amount_cents: 10, refund_amount_cents: 15).credit_note

    expect(note.reload).to have_attributes(total_amount_cents: 10 + 15, wallet_adjustment_amount_cents: 50 - 25,
      sub_total_including_taxes_amount_cents: 25, precise_total: 25)
  end

  context "with a coupon and a one-cent follow-up" do
    let(:gross) { 6000 }
    let(:wallet) { 1000 }
    let(:coupon) { 3000 }

    it "keeps the coupon and wallet separate without a negative adjustment" do
      notes = [4000, 1, 1999].map { |amount| issue(amount) }

      # The cumulative subtotal is one third of the gross, rounded at 4000, 4001 and 6000.
      expect(notes.map(&:total_amount_cents)).to eq([1333, 1334 - 1333, 2000 - 1334])
      expect(notes.map(&:coupons_adjustment_amount_cents)).to eq([2000, 0, 1000])
      expect(notes.map(&:wallet_adjustment_amount_cents)).to eq([4000 - 2000 - 1333, 0, 1999 - 1000 - 666])
      expect(invoice.reload.creditable_amount_cents).to eq(0)
    end
  end

  context "with tax already booked by a provider" do
    let(:tax) { 6 }

    before do
      create(:fee_applied_tax, fee:, tax: nil, tax_code: "vat", tax_rate: 10, amount_cents: tax, precise_amount_cents: tax)
      create(:invoice_applied_tax, invoice:, tax: nil, tax_code: "vat", tax_rate: 10, amount_cents: tax,
        fees_amount_cents: net, taxable_base_amount_cents: net)
    end

    it "returns half the booked tax and halves the taxable base only once" do
      expect(estimate).to have_attributes(credit_amount_cents: 25 + 3, refund_amount_cents: 25 + 3, taxes_amount_cents: 6 / 2)
      expect(estimate.applied_taxes.sole.base_amount_cents).to eq(50 / 2)
      expect(issue(50).total_amount_cents).to eq(25 + 3)
    end
  end

  context "when the entire fee was covered" do
    let(:wallet) { gross }

    it "leaves nothing to credit" do
      expect(estimate).to have_attributes(credit_amount_cents: 0, refund_amount_cents: 0, wallet_adjustment_amount_cents: 50)
    end
  end

  context "with a wallet that paid only after tax" do
    let(:wallet) { 0 }
    let(:after_tax_wallet) { 80 }

    it "keeps the original credit and limits the refund to the payment" do
      expect(estimate).to have_attributes(credit_amount_cents: 50, refund_amount_cents: 100 - 80, wallet_adjustment_amount_cents: 0)
    end
  end

  context "when a coupon is split across fees and a wallet fully covers one" do
    let(:invoice) do
      create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized,
        fees_amount_cents: 300, prepaid_credit_before_tax_amount_cents: 67, coupons_amount_cents: 67,
        sub_total_excluding_taxes_amount_cents: 166, sub_total_including_taxes_amount_cents: 166, total_amount_cents: 166)
    end
    let(:items) do
      [[100, "33.5", 67], [100, "33.5", 0], [100, 0, 0], [0, 0, 0]].map do |amount, discount, coverage|
        line = create(:product_fee, invoice:, subscription: nil, amount_cents: amount, precise_amount_cents: amount,
          precise_coupons_amount_cents: discount, precise_wallet_coverage_before_tax_amount_cents: coverage)
        {fee_id: line.id, amount_cents: amount}
      end
    end

    it "returns exactly the invoice subtotal and keeps the original discounts" do
      note = described_class.call!(invoice:, items:, credit_amount_cents: 300 - 67 - 67).credit_note

      expect(note.reload).to have_attributes(total_amount_cents: 166, coupons_adjustment_amount_cents: 67, wallet_adjustment_amount_cents: 67)
      expect(note.precise_total).to eq(100 + "66.5".to_d) # Uncovered fee plus the remaining discounted fee.
    end
  end
end
