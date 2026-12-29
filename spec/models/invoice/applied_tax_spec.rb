# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoice::AppliedTax do
  subject(:applied_tax) { create(:invoice_applied_tax) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }

  it_behaves_like "paper_trail traceable"

  it { is_expected.to belong_to(:organization) }

  it "lists the tax codes applied on the whole invoice" do
    expect(described_class::TAX_CODES_APPLICABLE_ON_WHOLE_INVOICE).to eq(
      %w[not_collecting juris_not_taxed reverse_charge customer_exempt transaction_exempt juris_has_no_tax unknown_taxation]
    )
  end

  describe "monetized amounts" do
    let(:applied_tax) do
      build_stubbed(:invoice_applied_tax, amount_currency: "USD", amount_cents: 20, fees_amount_cents: 100, taxable_base_amount_cents: 80)
    end

    it "returns each amount as money in the tax currency" do
      expect(applied_tax.amount).to eq(Money.new(20, "USD"))
      expect(applied_tax.fees_amount).to eq(Money.new(100, "USD"))
      expect(applied_tax.taxable_amount).to eq(Money.new(80, "USD"))
    end
  end

  describe "#provider_tax?" do
    subject(:provider_tax) { applied_tax.provider_tax? }

    let(:applied_tax) { build_stubbed(:invoice_applied_tax, tax: nil, taxable_base_amount_cents: 100) }

    it { is_expected.to be(true) }

    context "when the local tax definition was deleted" do
      let(:applied_tax) { build_stubbed(:invoice_applied_tax, tax: nil, taxable_base_amount_cents: 0) }

      it { is_expected.to be(false) }
    end

    context "when a local tax definition is present" do
      let(:applied_tax) { build_stubbed(:invoice_applied_tax, taxable_base_amount_cents: 100) }

      it { is_expected.to be(false) }
    end
  end

  describe "#applied_on_whole_invoice?" do
    subject(:applicable_on_whole_invoice) { applied_tax.applied_on_whole_invoice? }

    context "when applied tax represents special rule" do
      let(:applied_tax) { create(:invoice_applied_tax, tax_code: Invoice::AppliedTax::TAX_CODES_APPLICABLE_ON_WHOLE_INVOICE.sample) }

      it "is applicable on whole invoice" do
        expect(subject).to be(true)
      end
    end

    context "when normal applied tax" do
      it "is not applicable on whole invoice" do
        expect(subject).to be(false)
      end
    end
  end

  describe "#taxable_amount_cents" do
    before do
      applied_tax.fees_amount_cents = 150
    end

    context "when taxable_base_amount_cents is zero" do
      it "returns fees_amount_cents" do
        applied_tax.taxable_base_amount_cents = 0

        expect(applied_tax.taxable_amount_cents).to eq(150)
      end
    end

    context "when taxable_base_amount_cents is NOT zero" do
      it "returns taxable_base_amount_cents" do
        applied_tax.taxable_base_amount_cents = 100

        expect(applied_tax.taxable_amount_cents).to eq(100)
      end
    end
  end
end
