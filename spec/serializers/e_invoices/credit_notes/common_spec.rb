# frozen_string_literal: true

require "rails_helper"

RSpec.describe EInvoices::CreditNotes::Common do
  {
    ubl: [EInvoices::CreditNotes::Ubl::Builder, "//cac:TaxSubtotal/cbc:TaxAmount", "//cac:TaxTotal/cbc:TaxAmount",
      "//cac:TaxSubtotal/cbc:TaxableAmount"],
    cii: [EInvoices::CreditNotes::Cii::Builder, "//ram:ApplicableHeaderTradeSettlement/ram:ApplicableTradeTax/ram:CalculatedAmount",
      "//ram:SpecifiedTradeSettlementHeaderMonetarySummation/ram:TaxTotalAmount",
      "//ram:ApplicableHeaderTradeSettlement/ram:ApplicableTradeTax/ram:BasisAmount"]
  }.each do |format, (serializer, subtotal_path, total_path, basis_path)|
    it "uses the remaining rounded wallet share in the second #{format} credit note" do
      invoice = create(:invoice, prepaid_credit_before_tax_amount_cents: 50)
      fee = create(:fee, invoice:, amount_cents: 100, precise_amount_cents: 100, precise_wallet_coverage_before_tax_amount_cents: 50)
      first = create(:credit_note, invoice:, customer: invoice.customer, total_amount_cents: 26, taxes_amount_cents: 0)
      create(:credit_note_item, credit_note: first, fee:, amount_cents: 51, precise_amount_cents: 51)
      note = create(:credit_note, invoice:, customer: invoice.customer, total_amount_cents: 24, credit_amount_cents: 24, taxes_amount_cents: 0)
      create(:credit_note_item, credit_note: note, fee:, amount_cents: 49, precise_amount_cents: 49)

      expect(note.reload.sub_total_excluding_taxes_amount_cents).to eq(50 - 26)
      document = xml_document(format) { |xml| serializer.serialize(xml:, credit_note: note) }

      expect(document.at_xpath(basis_path).text).to eq("-0.24") # 50 - the first rounded 26
    end

    it "keeps the allocated line cents on the #{format} remainder of a void" do
      invoice = create(:invoice, status: :voided, prepaid_credit_before_tax_amount_cents: 60)
      net = 240 - 6 # three fees of 80 after the wallet, less the requested credit
      note = create(:credit_note, invoice:, customer: invoice.customer, total_amount_cents: net, credit_amount_cents: net, taxes_amount_cents: 0)
      [97, 98, 97].each do |cents|
        fee = create(:fee, invoice:, amount_cents: 100, precise_amount_cents: 100, precise_wallet_coverage_before_tax_amount_cents: 20)
        create(:credit_note_item, credit_note: note, fee:, amount_cents: cents, precise_amount_cents: "97.5")
      end

      document = xml_document(format) { |xml| serializer.serialize(xml:, credit_note: note.reload) }
      lines = (format == :ubl) ? "//cac:CreditNoteLine/cbc:LineExtensionAmount" : "//ram:SpecifiedTradeSettlementLineMonetarySummation/ram:LineTotalAmount"
      gross = (format == :ubl) ? "//cac:LegalMonetaryTotal/cbc:LineExtensionAmount" : "//ram:SpecifiedTradeSettlementHeaderMonetarySummation/ram:LineTotalAmount"
      expect(document.xpath(lines).map(&:text)).to match_array(%w[-0.97 -0.98 -0.97])
      expect(document.at_xpath(gross).text).to eq("-2.92") # -(97 + 98 + 97)
      expect(document.at_xpath(basis_path).text).to eq("-2.34") # -(292 - 58 wallet)
    end

    context "when the #{format} remainder has a rounding cent assigned to the higher rate" do
      let(:invoice) { create(:invoice, status: :voided, prepaid_credit_before_tax_amount_cents: 20) }
      let(:credit_note) do
        create(:credit_note, invoice:, customer: invoice.customer, taxes_amount_cents: 18, total_amount_cents: 180 + 18)
      end

      before do
        # Both 90-cent bases have half-cent VAT. The first note already rounded the 5% rate up.
        [[5, 4], [15, 14]].each do |rate, booked|
          fee = create(:fee, invoice:, amount_cents: 110, precise_amount_cents: 110,
            precise_wallet_coverage_before_tax_amount_cents: 10, taxes_rate: rate)
          create(:credit_note_item, credit_note:, fee:, amount_cents: 99, precise_amount_cents: 99)
          create(:credit_note_applied_tax, credit_note:, tax_rate: rate, amount_cents: booked)
        end
      end

      it "uses the VAT booked on the note for each rate" do
        document = xml_document(format) { |xml| serializer.serialize(xml:, credit_note: credit_note.reload) }
        expect(document.xpath(subtotal_path).map(&:text)).to eq(%w[-0.04 -0.14])
      end
    end

    context "with #{format} serialization and multiple native tax rates" do
      subject(:document) { xml_document(format) { |xml| serializer.serialize(xml:, credit_note:) } }

      let(:invoice) { create(:invoice) }
      let(:credit_note) { create(:credit_note, invoice:, customer: invoice.customer) }
      let(:tax10) { create(:tax, organization: invoice.organization, rate: 10) }
      let(:tax20) { create(:tax, organization: invoice.organization, rate: 20) }
      let(:amounts) { [4, 2] }
      let(:coupons) { [0, 0] }
      let(:fee10) do
        create(:fee, invoice:, amount_cents: amounts[0], precise_amount_cents: amounts[0],
          precise_coupons_amount_cents: coupons[0])
      end
      let(:fee20) do
        create(:fee, invoice:, amount_cents: amounts[1], precise_amount_cents: amounts[1],
          precise_coupons_amount_cents: coupons[1])
      end

      before do
        [[fee10, tax10], [fee20, tax20]].each do |fee, tax|
          Fees::ApplyTaxesService.call!(fee:, tax_codes: [tax.code])
          fee.save!
          create(:credit_note_item, credit_note:, fee:,
            amount_cents: fee.amount_cents, precise_amount_cents: fee.precise_amount_cents)
        end
        Invoices::ApplyTaxesService.call!(invoice:)
        invoice.save!
        credit_note.reload
        CreditNotes::ComputeTaxesService.call!(credit_note:)
      end

      it "reconciles fractional tax groups to the booked total without changing their bases" do
        expect(credit_note.precise_taxes_amount_cents).to eq(0.8.to_d)
        expect(credit_note.taxes_amount_cents).to eq(1)
        expect(document.xpath(subtotal_path).sum { |node| node.text.to_d }).to eq(-0.01.to_d)
        expect(document.at_xpath(total_path).text.to_d).to eq(-0.01.to_d)
        expect(document.xpath(basis_path).map { |node| node.text.to_d }).to match_array([-0.04.to_d, -0.02.to_d])
      end

      context "with coupons deducted before tax" do
        let(:amounts) { [8, 4] }
        let(:coupons) { [4, 2] }

        it "allocates the booked tax using the discounted bases" do
          expect(document.xpath(subtotal_path).sum { |node| node.text.to_d }).to eq(-0.01.to_d)
          expect(document.at_xpath(total_path).text.to_d).to eq(-0.01.to_d)
          expect(document.xpath(basis_path).map { |node| node.text.to_d }).to match_array([-0.04.to_d, -0.02.to_d])
        end
      end
    end
  end
end
