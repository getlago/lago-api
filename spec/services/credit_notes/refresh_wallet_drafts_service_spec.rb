# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::RefreshWalletDraftsService do
  subject(:refresh) { described_class.call!(invoice:) }

  let(:invoice) do
    create(:invoice, invoice_type: :contract, status: :finalized, fees_amount_cents: 100,
      prepaid_credit_before_tax_amount_cents: 50, sub_total_excluding_taxes_amount_cents: 100 - 50,
      sub_total_including_taxes_amount_cents: 50, total_amount_cents: 50)
  end
  let(:fee) do
    create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
      precise_wallet_coverage_before_tax_amount_cents: 50)
  end
  let(:note) { create_half_credit }

  def create_half_credit
    credit_note = create(:credit_note, :draft, invoice:, customer: invoice.customer,
      credit_amount_cents: 50, total_amount_cents: 50, balance_amount_cents: 50, taxes_amount_cents: 0)
    create(:credit_note_item, credit_note:, fee:, amount_cents: 50, precise_amount_cents: 50)
    credit_note
  end

  before { note }

  context "with two partial credits" do
    let(:second) { create_half_credit }

    before do
      second
      allow(CreditNotes::ComputeTaxesService).to receive(:call!).and_call_original
    end

    it "books the earlier credit before calculating the next one" do
      refresh

      expect(CreditNotes::ComputeTaxesService).to have_received(:call!).with(credit_note: note).ordered
      expect(CreditNotes::ComputeTaxesService).to have_received(:call!).with(credit_note: second).ordered
      expect([note, second].map { it.reload.total_amount_cents }).to eq([25, 25])
    end
  end

  context "when taxes are pending" do
    before { invoice.update!(status: :pending, tax_status: :pending) }

    it "leaves a draft with items untouched until the tax answer arrives" do
      expect { refresh }.not_to change { note.reload.attributes }
    end
  end

  context "with provider taxes" do
    before { create(:invoice_applied_tax, invoice:, tax: nil, taxable_base_amount_cents: 50) }

    it "reports the finalized credit once after commit" do
      expect { refresh }.to have_enqueued_job_after_commit(CreditNotes::ProviderTaxes::ReportJob).with(credit_note: note)
      expect(note.reload).to be_finalized
    end
  end
end
