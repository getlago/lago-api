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
    issue_items([{fee_id: fee.id, amount_cents: amount}])
  end

  def issue_items(lines)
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

  context "when the invoice was voided without generating a credit note" do
    let(:gross) { 2 * 10_000 }
    let(:wallet) { 10_000 }
    let(:tax) { 2_000 } # 20% of the uncovered fee.
    let(:invoice) do
      create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized, payment_status: :pending,
        fees_amount_cents: gross, prepaid_credit_before_tax_amount_cents: wallet,
        sub_total_excluding_taxes_amount_cents: net, taxes_amount_cents: tax,
        sub_total_including_taxes_amount_cents: net + tax, total_amount_cents: net + tax)
    end
    let(:covered) do
      create(:product_fee, invoice:, subscription: nil, amount_cents: wallet, precise_amount_cents: wallet,
        precise_wallet_coverage_before_tax_amount_cents: wallet, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
    end
    let(:uncovered) do
      create(:product_fee, invoice:, subscription: nil, amount_cents: net, precise_amount_cents: net,
        taxes_amount_cents: tax, taxes_precise_amount_cents: tax, taxes_rate: 20)
    end
    let(:vat) { create(:tax, organization:, rate: 20) }
    let(:items) { [{fee_id: uncovered.id, amount_cents: net}] }

    before do
      covered
      create(:fee_applied_tax, fee: uncovered, tax: vat, amount_cents: tax, precise_amount_cents: tax)
      create(:invoice_applied_tax, invoice:, tax: vat, amount_cents: tax, fees_amount_cents: net)
      Invoices::VoidService.call!(invoice:)
    end

    it "estimates and issues the full amount of the uncovered fee with its tax" do
      expect(estimate).to have_attributes(credit_amount_cents: net + tax, taxes_amount_cents: tax)
      note = described_class.call!(invoice:, items:, credit_amount_cents: net + tax).credit_note

      expect(note.reload).to have_attributes(total_amount_cents: net + tax, taxes_amount_cents: tax,
        wallet_adjustment_amount_cents: 0)
    end

    context "when only the covered fee is selected" do
      let(:items) { [{fee_id: covered.id, amount_cents: wallet}] }

      it "leaves nothing to credit and rejects the invoice-wide share" do
        expect(estimate).to have_attributes(credit_amount_cents: 0, taxes_amount_cents: 0)
        result = described_class.call(invoice:, items:, credit_amount_cents: (net + tax) / 2)

        expect(result).not_to be_success
        expect(invoice.credit_notes).to be_empty
      end
    end
  end

  context "when a partial refund rounds down on each fee" do
    let(:gross) { 2 * 100 }
    let(:wallet) { 2 * 60 }
    let(:fees) do
      create_list(:product_fee, 2, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
        precise_wallet_coverage_before_tax_amount_cents: 60, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
    end
    let(:items) { fees.map { |line| {fee_id: line.id, amount_cents: 100 - 31} } }

    it "refunds the recorded balance when the remaining fees are credited" do
      # Each fee returns 31% of 40 cents, rounded to 12 cents.
      first_items = fees.map { |line| {fee_id: line.id, amount_cents: 31} }
      described_class.call!(invoice:, items: first_items, refund_amount_cents: 2 * 12)

      remaining = 2 * (40 - 12)
      expect(invoice.reload.creditable_amount_cents).to eq(remaining)
      expect(estimate).to have_attributes(credit_amount_cents: remaining, refund_amount_cents: remaining)
      described_class.call!(invoice:, items:, refund_amount_cents: estimate.refund_amount_cents)
      expect(invoice.reload.refundable_amount_cents).to eq(0)
    end
  end

  context "when four partial credits each cover a quarter of the fee" do
    let(:tax) { 10 } # 20% of the uncovered 50 cents.
    let(:vat) { create(:tax, organization:, rate: 20) }
    let(:items) { [{fee_id: fee.id, amount_cents: gross / 4}] }
    let(:notes) { Array.new(4) { issue(gross / 4) } }

    before do
      fee.update!(taxes_rate: vat.rate)
      create(:fee_applied_tax, fee:, tax: vat, amount_cents: tax, precise_amount_cents: tax)
      create(:invoice_applied_tax, invoice:, tax: vat, amount_cents: tax, fees_amount_cents: net)
    end

    it "uses the recorded subtotal for the estimated and issued VAT bases" do
      issue(gross / 4)
      expect(estimate.applied_taxes.sole.base_amount_cents).to eq(25 - 13) # Half of 50 less the first credit.

      rest = Array.new(3) { issue(gross / 4) }
      expect(rest.map { it.reload.applied_taxes.sole.base_amount_cents }).to eq([12, 13, 12])
      expect(rest.map(&:taxes_amount_cents)).to eq([2, 3, 2]) # Each quarter of 10 cents is 2.5 before rounding.
    end

    %i[anrok avalara].each do |provider|
      context "when reporting the issued notes to #{provider}" do
        let(:integration) { create(:"#{provider}_integration", organization:) }
        let(:integration_customer) { create(:"#{provider}_customer", integration:, customer:) }

        it "reports the same 50 cents even when the notes are sent after the last credit" do
          payloads = notes.map do |note|
            Integrations::Aggregator::Taxes::CreditNotes::Payloads::Factory.new_instance(
              integration:, customer:, integration_customer:, credit_note: note.reload
            ).body.sole.fetch("fees").sole
          end

          # Rounding the cumulative 12.5-cent shares gives 13, 25, 38 and 50 cents.
          if provider == :anrok
            expect(payloads.pluck("amount_cents")).to eq([-13, -12, -13, -12])
          else
            expect(payloads.pluck("amount")).to eq(%w[-0.13 -0.12 -0.13 -0.12])
          end
        end
      end
    end
  end

  context "when partial credits span two VAT rates" do
    let(:gross) { 2 * 100 }
    let(:wallet) { 2 * 50 }
    let(:tax) { 5 + 10 } # 10% and 20% on 50 cents each.
    let(:rates) { [10, 20] }
    let(:fees) do
      rates.zip([SecureRandom.uuid, SecureRandom.uuid].sort).map do |rate, id|
        vat = create(:tax, organization:, rate:)
        line = create(:product_fee, id:, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
          precise_wallet_coverage_before_tax_amount_cents: 50, taxes_rate: rate,
          taxes_amount_cents: rate / 2, taxes_precise_amount_cents: rate / 2)
        create(:fee_applied_tax, fee: line, tax: vat, amount_cents: rate / 2, precise_amount_cents: rate / 2)
        create(:invoice_applied_tax, invoice:, tax: vat, amount_cents: rate / 2, fees_amount_cents: 50)
        line
      end
    end
    let(:notes) do
      [[25, 0], [25, 25], [50, 75]].map do |amounts|
        issue_items(fees.zip(amounts).filter_map { |line, amount| {fee_id: line.id, amount_cents: amount} if amount.positive? })
      end
    end

    it "keeps each fee's cumulative cents in the VAT bases" do
      # The first fee has already returned 13 cents. Its next quarter returns 25 - 13, the second fee's first returns 13.
      bases = notes.map { |note| note.reload.applied_taxes.order(:tax_rate).pluck(:base_amount_cents) }
      expect(bases).to eq([[13], [12, 13], [50 - 25, 50 - 13]])
    end

    context "when the higher rate was credited first" do
      let(:rates) { [20, 10] }

      it "uses the booked basis per rate in both XML formats, even after another credit" do
        note = notes.second.reload
        ubl = EInvoices::CreditNotes::Ubl::CreateService.call!(credit_note: note).xml
        cii = EInvoices::CreditNotes::Cii::CreateService.call!(credit_note: note).xml
        expect(note.applied_taxes.order(:tax_rate).pluck(:base_amount_cents)).to eq([13, 12])
        expect(Nokogiri::XML(ubl).remove_namespaces!.xpath("//TaxSubtotal/TaxableAmount").map(&:text)).to eq(%w[-0.13 -0.12])
        expect(Nokogiri::XML(cii).remove_namespaces!.xpath("//ApplicableHeaderTradeSettlement/ApplicableTradeTax/BasisAmount").map(&:text))
          .to eq(%w[-0.13 -0.12])
      end
    end

    %i[anrok avalara].each do |provider|
      context "when reporting the second note to #{provider} after the final credit" do
        let(:integration) { create(:"#{provider}_integration", organization:) }
        let(:integration_customer) { create(:"#{provider}_customer", integration:, customer:) }

        it "reports the cents credited on each fee at issuance" do
          payload = Integrations::Aggregator::Taxes::CreditNotes::Payloads::Factory.new_instance(
            integration:, customer:, integration_customer:, credit_note: notes.second.reload
          ).body.sole.fetch("fees")

          amount_key = (provider == :anrok) ? "amount_cents" : "amount"
          amounts = (provider == :anrok) ? [-12, -13] : %w[-0.12 -0.13]
          expect(payload.pluck("item_id", amount_key)).to match_array(fees.map(&:item_id).zip(amounts))
        end
      end
    end
  end

  context "when only the fee without wallet coverage is taxed" do
    let(:gross) { 4 * 100 }
    let(:wallet) { 3 * 50 }
    let(:tax) { 20 }
    let(:vat) { create(:tax, organization:, rate: 20) }
    let(:taxed) { create(:product_fee, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100, taxes_rate: 20, taxes_amount_cents: tax) }
    let(:covered) do
      create_list(:product_fee, 3, invoice:, subscription: nil, amount_cents: 100, precise_amount_cents: 100,
        precise_wallet_coverage_before_tax_amount_cents: 50)
    end
    let(:items) { [{fee_id: taxed.id, amount_cents: 100}] + covered.map { |line| {fee_id: line.id, amount_cents: 25} } }

    before do
      create(:fee_applied_tax, fee: taxed, tax: vat, amount_cents: tax, precise_amount_cents: tax)
      create(:invoice_applied_tax, invoice:, tax: vat, amount_cents: tax, fees_amount_cents: 100)
    end

    it "keeps the full 100 cents taxable when each wallet share rounds from 12.5 to 13" do
      expect(estimate.sub_total_excluding_taxes_amount_cents).to eq(100 + 3 * 13)
      expect(estimate.applied_taxes.sole.base_amount_cents).to eq(100)
    end
  end

  context "when storing each partial credit loses a fraction of the tax" do
    let(:gross) { 90 }
    let(:wallet) { 75 }
    let(:tax) { 2 } # 10% of the uncovered 15 cents rounds from 1.5 to 2.
    let(:vat) { create(:tax, organization:, rate: 10) }
    let(:notes) { [8, 8, gross - 8 - 8].map { |amount| issue(amount).reload } }

    before do
      fee.update!(taxes_rate: 10, taxes_precise_amount_cents: "1.5")
      create(:fee_applied_tax, fee:, tax: vat, tax_rate: 10, amount_cents: tax, precise_amount_cents: "1.5")
      create(:invoice_applied_tax, invoice:, tax: vat, tax_rate: 10, amount_cents: tax, fees_amount_cents: net)
    end

    def ubl_document(note)
      xml = EInvoices::CreditNotes::Ubl::CreateService.call!(credit_note: note).xml
      Nokogiri::XML(xml).remove_namespaces!
    end

    it "returns all the invoiced tax on the last credit" do
      # The stored tax shares add up to 0.13333 + 0.13333 + 1.23333 = 1.49999.
      expect(notes.map(&:taxes_amount_cents)).to eq([0, 0, tax])
      expect(notes.last.applied_taxes.sole.amount_cents).to eq(tax)
      expect(notes.sum(&:total_amount_cents)).to eq(net + tax)
      expect(invoice.reload.creditable_amount_cents).to eq(0)
    end

    it "reports the full remaining VAT in the last UBL credit note" do
      expect(ubl_document(notes.last).at_xpath("//TaxTotal/TaxAmount").text).to eq("-0.02") # 2 cents of VAT, none credited yet.
    end

    it "reports the second credit's booked payable amount in UBL" do
      # The first two credits return 3 cents in total (16 × 15 / 90), including 1 cent on the first.
      expect(ubl_document(notes.second).at_xpath("//LegalMonetaryTotal/PayableAmount").text).to eq("-0.02")
    end

    it "includes the remaining booked VAT in the last credit's subtotal" do
      expect(notes.last.sub_total_including_taxes_amount_cents).to eq(net - 3 + tax) # The first two credits returned 1 + 2 cents.
    end

    it "keeps the VAT rate on the uncovered portion of a partial credit" do
      expect(notes.first.taxes_rate).to eq(vat.rate)
    end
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
