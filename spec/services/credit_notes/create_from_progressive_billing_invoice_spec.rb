# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::CreateFromProgressiveBillingInvoice do
  subject(:credit_service) { described_class.new(progressive_billing_invoice:, amount:, reason:) }

  let(:reason) { :other }
  let(:tax) { create(:tax, organization:, rate: 20) }
  let(:fee1) do
    create(
      :fee,
      invoice: progressive_billing_invoice,
      amount_cents: 80,
      taxes_amount_cents: 16,
      taxes_rate: 20
    )
  end
  let(:fee2) do
    create(
      :fee,
      invoice: progressive_billing_invoice,
      amount_cents: 40,
      taxes_amount_cents: 8,
      taxes_rate: 20
    )
  end
  let(:fee1_applied_tax) { create(:fee_applied_tax, tax:, fee: fee1) }
  let(:fee2_applied_tax) { create(:fee_applied_tax, tax:, fee: fee2) }
  let(:invoice_applied_tax) { create(:invoice_applied_tax, invoice: progressive_billing_invoice, tax:) }
  let(:amount) { 0 }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:invoice_type) { :progressive_billing }
  let_it_be(:customer) { create(:customer) }

  let_it_be(:progressive_billing_invoice) do
    create(
      :invoice,
      customer:,
      organization:,
      currency: "EUR",
      fees_amount_cents: 120,
      total_amount_cents: 120,
      invoice_type:
    )
  end

  before do
    progressive_billing_invoice
    fee1
    fee2
    fee1_applied_tax
    fee2_applied_tax
    invoice_applied_tax
  end

  describe "#call" do
    it "does nothing when amount is zero" do
      expect { credit_service.call }.not_to change(CreditNote, :count)
    end

    context "with amount greater than zero" do
      let(:amount) { 100 }

      context "when called with a subscription invoice" do
        let(:progressive_billing_invoice) do
          create(
            :invoice,
            customer:,
            organization:,
            currency: "EUR",
            fees_amount_cents: 120,
            total_amount_cents: 120,
            invoice_type:
          )
        end
        let(:invoice_type) { :subscription }

        it "fails when the passed in invoice is not a progressive billing invoice" do
          result = credit_service.call
          expect(result).not_to be_success
        end
      end

      context "when credit_amount_cents is zero" do
        let(:amount) { 102 }

        let(:cn_ats_result) do
          CreditNotes::ApplyTaxesService::Result.new.tap do |result|
            result.coupons_adjustment_amount_cents = 102.0
            result.taxes_amount_cents = 0.0
            result.precise_taxes_amount_cents = 0.0
          end
        end

        before do
          allow(CreditNotes::ApplyTaxesService).to receive(:call).once.and_return(cn_ats_result)
        end

        it "does not create a credit note" do
          expect { credit_service.call }.not_to change(CreditNote, :count)
        end
      end

      it "creates a credit note for all required fees" do
        result = credit_service.call
        credit_note = result.credit_note

        expect(credit_note.credit_amount_cents).to eq(120)
        expect(credit_note.items.size).to eq(2)

        credit_fee1 = credit_note.items.find { |i| i.fee == fee1 }
        expect(credit_fee1.amount_cents).to eq(80)
        credit_fee2 = credit_note.items.find { |i| i.fee == fee2 }
        expect(credit_fee2.amount_cents).to eq(20)
        expect(credit_note.applied_taxes.length).to eq(1)
        expect(credit_note.applied_taxes.first.tax_code).to eq(invoice_applied_tax.tax_code)
        expect(credit_note.applied_taxes.first.tax_id).to eq(tax.id)
      end

      # this scenario is possible with multiple progressive billing invoices, when on latest progressive billing invice we try to refund
      # sum of all PB invoices
      context "when called with amount higher then sum of creditable amounts on fees" do
        let(:amount) { 130 }

        it "fails with error" do
          result = credit_service.call
          expect(result).not_to be_success
          expect(result.error.code).to eq("creditable_amount_is_less_than_requested")
        end
      end
    end

    context "with a coupon and two taxes" do
      let(:amount) { 140 }
      let(:progressive_billing_invoice) do
        create(
          :invoice,
          customer:,
          organization:,
          currency: "EUR",
          fees_amount_cents: 373,
          total_amount_cents: 373,
          invoice_type:
        )
      end
      let(:fee1) do
        create(
          :fee,
          invoice: progressive_billing_invoice,
          amount_cents: 333,
          precise_amount_cents: 333,
          precise_coupons_amount_cents: 33
        )
      end
      let(:tax) { create(:tax, organization:, rate: 7.5) }
      let(:fee1_applied_tax) { create(:fee_applied_tax, tax:, fee: fee1, tax_rate: 7.5) }
      let(:second_tax) { create(:tax, organization:, rate: 2.5) }

      before do
        create(:fee_applied_tax, tax: second_tax, fee: fee1, tax_rate: 2.5)
        create(:invoice_applied_tax, invoice: progressive_billing_invoice, tax: second_tax)
      end

      it "adds the cent lost by rounding each tax on its own" do
        credit_note = credit_service.call.credit_note

        # coupon share: 33 * 140 / 333 = 13.87387, base: 126.12613
        # requested credit, taxes rounded one by one: (140 - 13.87387 + 9 + 3).round = 138
        # the credit note rounds the sum of the taxes once: 9.45946 + 3.15315 = 12.61261, so 13
        # 138 - 13 = 125 is lower than the sub total 126, so one cent is added
        expect(credit_note).to have_attributes(
          total_amount_cents: 139,
          taxes_amount_cents: 13,
          coupons_adjustment_amount_cents: 14,
          credit_amount_cents: 139,
          balance_amount_cents: 139
        )
        expect(credit_note.precise_taxes_amount_cents.round(5)).to eq(BigDecimal("12.61261"))
        expect(credit_note.applied_taxes.to_h { |t| [t.tax_rate, t.amount_cents] }).to eq(7.5 => 10, 2.5 => 3)
      end
    end
  end
end
