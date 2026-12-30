# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::RefreshDraftService do
  subject(:refresh_service) { described_class.new(credit_note:, fee:, old_fee_values:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:invoice) { create(:invoice, organization:, customer:, fees_amount_cents: 100, coupons_amount_cents: 20) }
  let(:tax) { create(:tax, organization:, rate: 20) }
  let(:old_fee_values) do
    [
      {
        credit_note_item_id: credit_note_item.id,
        fee_amount_cents: credit_note_item.fee&.amount_cents
      }
    ]
  end

  describe "#call" do
    let(:status) { :draft }
    let(:fee) { create(:fee, invoice:, taxes_rate: 20, amount_cents: 100, precise_coupons_amount_cents: 20) }
    let(:fee_applied_tax) { create(:fee_applied_tax, tax:, fee:, amount_cents: 0) }
    let(:invoice_applied_tax) { create(:invoice_applied_tax, tax:, invoice:) }
    let(:credit_note_item) { create(:credit_note_item, credit_note:, fee: create(:fee, invoice:, taxes_rate: 0)) }
    let(:credit_note) do
      create(
        :credit_note,
        invoice:,
        status:,
        taxes_rate: 0,
        taxes_amount_cents: 0,
        credit_amount_cents: 100,
        balance_amount_cents: 100,
        total_amount_cents: 100
      )
    end

    before do
      fee_applied_tax
      invoice_applied_tax
      credit_note_item
    end

    context "when credit_note is finalized" do
      let(:status) { :finalized }

      it "does not refresh it" do
        expect { refresh_service.call }.not_to change(credit_note, :updated_at)
      end
    end

    it "assigns credit note to the fee" do
      expect { refresh_service.call }.to change { credit_note.reload.items.pluck(:fee_id) }.to([fee.id])
    end

    it "updates vat amounts of the credit note" do
      expect { refresh_service.call }
        .to change { credit_note.reload.taxes_amount_cents }.from(0).to(8)
        .and change(credit_note, :coupons_adjustment_amount_cents).from(0).to(10)
        .and change(credit_note, :credit_amount_cents).from(100).to(48)
        .and change(credit_note, :balance_amount_cents).from(100).to(48)
        .and change(credit_note, :total_amount_cents).from(100).to(48)
    end

    context "with a coupon and two taxes" do
      let(:fee) { create(:fee, invoice:, amount_cents: 333, precise_amount_cents: 333, precise_coupons_amount_cents: 33) }
      let(:credit_note_item) do
        create(
          :credit_note_item,
          credit_note:,
          amount_cents: 140,
          precise_amount_cents: 140,
          fee: create(:fee, invoice:, amount_cents: 333, precise_amount_cents: 333, taxes_rate: 0)
        )
      end
      let(:tax) { create(:tax, organization:, rate: 7.5) }
      let(:fee_applied_tax) { create(:fee_applied_tax, tax:, fee:, tax_rate: 7.5) }
      let(:second_tax) { create(:tax, organization:, rate: 2.5) }

      before do
        create(:fee_applied_tax, tax: second_tax, fee:, tax_rate: 2.5)
        create(:invoice_applied_tax, tax: second_tax, invoice:)
      end

      it "rounds the sum of the taxes once" do
        refresh_service.call

        credit_note.reload
        # coupon share: 33 * 140 / 333 = 13.87387, base: 126.12613
        # taxes: 9.45946 + 3.15315 = 12.61261, rounded to 13
        # total: (140 - 13.87387 + 13).round = 139, the same with the unrounded taxes
        # sub total: 126 = 139 - 13, so no adjustment
        expect(credit_note).to have_attributes(
          total_amount_cents: 139,
          taxes_amount_cents: 13,
          coupons_adjustment_amount_cents: 14,
          credit_amount_cents: 139,
          balance_amount_cents: 139
        )
        expect(credit_note.precise_taxes_amount_cents.round(5)).to eq(BigDecimal("12.61261"))
        expect(credit_note.applied_taxes.map { |t| [t.tax_rate, t.amount_cents] }).to contain_exactly([7.5, 10], [2.5, 3])
      end
    end
  end
end
