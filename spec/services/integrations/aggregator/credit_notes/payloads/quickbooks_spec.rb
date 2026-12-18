# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::CreditNotes::Payloads::Quickbooks do
  subject(:payload) { described_class.new(integration_customer:, credit_note:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { create(:billing_entity, organization:) }
  let(:customer) { create(:customer, organization:, billing_entity:, currency:) }
  let(:integration) { create(:quickbooks_integration, organization:) }
  let(:integration_customer) { create(:quickbooks_customer, customer:, integration:) }

  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:) }
  let(:api_metric) { create(:billable_metric, organization:, name: "API calls") }
  let(:api_charge) { create(:standard_charge, plan:, organization:, billable_metric: api_metric) }

  let(:currency) { "USD" }
  let(:invoice_number) { "LAGO-0001" }
  let(:invoice) { create(:invoice, customer:, organization:, billing_entity:, currency:, number: invoice_number) }
  let(:subscription_fee) { create(:fee, invoice:, subscription:, amount_cents: 2_000, amount_currency: currency) }
  let(:api_fee) do
    create(:charge_fee, invoice:, subscription:, charge: api_charge, amount_cents: 1_000, amount_currency: currency, invoice_display_name: "API calls")
  end

  let(:item_amounts) { [2_000, 1_000] }
  let(:precise_coupons_adjustment_amount_cents) { 300 }
  let(:taxes_amount_cents) { 270 }
  let(:total_amount_cents) { 2_970 }
  let(:credit_note) do
    create(
      :credit_note,
      customer:,
      invoice:,
      organization:,
      issuing_date: Date.new(2026, 12, 3),
      total_amount_currency: currency,
      credit_amount_currency: currency,
      balance_amount_currency: currency,
      precise_coupons_adjustment_amount_cents:,
      coupons_adjustment_amount_cents: precise_coupons_adjustment_amount_cents.round,
      taxes_amount_cents:,
      total_amount_cents:,
      credit_amount_cents: total_amount_cents,
      balance_amount_cents: total_amount_cents
    )
  end
  let(:items) do
    [subscription_fee, api_fee].zip(item_amounts).map do |fee, precise_amount_cents|
      create(:credit_note_item, credit_note:, fee:, precise_amount_cents:, amount_cents: precise_amount_cents.round, amount_currency: currency)
    end
  end

  let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: "0", external_id: "TAX-0") }
  let(:tax_mapping) do
    tax_code
    create(:quickbooks_collection_mapping, integration:, mapping_type: :tax, settings: {external_id: "TAX-0"})
  end
  let(:subscription_mapping) do
    create(:quickbooks_collection_mapping, integration:, mapping_type: :subscription_fee, settings: {external_id: "QB-SUB"})
  end
  let(:coupon_mapping) do
    create(:quickbooks_collection_mapping, integration:, mapping_type: :coupon, settings: {external_id: "QB-COUPON"})
  end
  let(:api_mapping) { create(:quickbooks_mapping, integration:, mappable: api_metric, settings: {external_id: "QB-API"}) }
  let(:mappings) { [tax_mapping, subscription_mapping, coupon_mapping, api_mapping] }

  before do
    mappings
    items
  end

  def qb_line(item_id, description, amount)
    {
      "detailType" => "SalesItemLineDetail",
      "amount" => amount,
      "description" => description,
      "salesItemLineDetail" => {
        "itemRef" => {"value" => item_id},
        "qty" => 1,
        "unitPrice" => amount,
        "taxCodeRef" => {"value" => "TAX"}
      }
    }
  end

  def amounts(body)
    body["line"].map { |line| line["amount"] }
  end

  def expect_failure(code)
    expect { payload.body }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq(code) }
  end

  describe "#body" do
    it "sends every item, the coupon as a negative taxable line and Lago's tax on the tax mapping" do
      expect(payload.body).to eq(
        "customerRef" => {"value" => integration_customer.external_customer_id},
        "txnDate" => "2026-12-03",
        "docNumber" => "LAGO-0001-CN001",
        "customerMemo" => {"value" => "Credit note LAGO-0001-CN001"},
        "currencyRef" => {"value" => "USD"},
        "privateNote" => "Lago Credit Note: #{credit_note.id}",
        "requestId" => credit_note.id,
        "line" => [
          qb_line("QB-SUB", "Subscription", 20),
          qb_line("QB-API", "API calls", 10),
          qb_line("QB-COUPON", "Coupons", -3)
        ],
        "txnTaxDetail" => {"txnTaxCodeRef" => {"value" => "TAX-0"}, "totalTax" => 2.7}
      )
    end

    context "with a coupon prorated to half a cent" do
      let(:item_amounts) { [1_000, 1_000] }
      let(:precise_coupons_adjustment_amount_cents) { BigDecimal("333.5") }
      let(:taxes_amount_cents) { 0 }
      let(:total_amount_cents) { 1_667 }

      it "rounds the coupon so the lines add up to Lago's subtotal of 16.67" do
        expect(credit_note.coupons_adjustment_amount_cents).to eq(334)
        expect(amounts(payload.body)).to eq([10, 10, -3.33])
      end

      context "when the previous note already took the rounding cent" do
        let(:invoice) { create(:invoice, :voided, customer:, organization:, billing_entity:, currency:, number: invoice_number, voided_at: 1.day.ago) }
        let(:total_amount_cents) { 2_000 - 334 }

        it "uses the lower subtotal for the other half of the split" do
          expect(amounts(payload.body)).to eq([10, 10, -3.34])
        end
      end
    end

    context "when voiding after repeated fractional credits", :premium do
      let(:invoice) do
        create(:invoice, customer:, organization:, billing_entity:, currency:, number: invoice_number,
          status: :finalized, payment_status: :pending, total_paid_amount_cents: 0, version_number: 3)
      end
      let(:items) { credit_note.items }
      let(:credit_note) do
        fee = create(:fee, invoice:, subscription:, amount_currency: currency, amount_cents: 100, precise_amount_cents: 100,
          taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
        Invoices::ComputeAmountsFromFees.call!(invoice: invoice.reload).invoice.save!
        3.times do
          note = CreditNotes::CreateService.call!(invoice: invoice.reload, reason: :other, credit_amount_cents: 1,
            items: [{fee_id: fee.id, amount_cents: "1.4"}]).credit_note
          CreditNotes::VoidService.call!(credit_note: note)
        end
        Invoices::VoidService.call!(invoice: invoice.reload, params: {generate_credit_note: true, credit_amount: 100 - 3})
        invoice.reload.credit_notes.order(:sequential_id).last
      end

      it "exports the 97 booked cents even though the precise fee has 95.8 left" do
        expect(items.sole.precise_amount_cents).to eq(100 - 3 * BigDecimal("1.4"))
        expect(amounts(payload.body)).to eq([0.97])
      end
    end

    context "with items prorated to fractions of a cent" do
      let(:item_amounts) { [BigDecimal("1666.66667"), BigDecimal("1666.66667"), BigDecimal("1666.66666")] }
      let(:precise_coupons_adjustment_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:total_amount_cents) { 5_000 }
      let(:storage_fee) { create(:fee, invoice:, subscription:, amount_cents: 1_667, amount_currency: currency) }
      let(:items) do
        [subscription_fee, api_fee, storage_fee].zip(item_amounts).map do |fee, precise_amount_cents|
          create(:credit_note_item, credit_note:, fee:, precise_amount_cents:, amount_cents: precise_amount_cents.round, amount_currency: currency)
        end
      end

      it "moves each line at most one cent so the lines add up to the total" do
        expect(items.sum(&:amount_cents)).to eq(5_001)
        expect(amounts(payload.body)).to eq([16.67, 16.67, 16.66])
      end
    end

    context "with the sandbox matrix numbers" do
      # Real Lago credit notes from the 2026-12-03 sandbox run, each matched by QuickBooks to the cent.
      let(:items) do
        [create(:credit_note_item, credit_note:, fee: subscription_fee, precise_amount_cents: item_amount, amount_cents: item_amount.round, amount_currency: currency)]
      end

      context "with a partial credit note on a 20% coupon invoice (memo 2413)" do
        let(:item_amount) { BigDecimal("3333") }
        let(:precise_coupons_adjustment_amount_cents) { BigDecimal("666.6") }
        let(:taxes_amount_cents) { 533 }
        let(:total_amount_cents) { 3_199 }

        it "sends 33.33, -6.67 and 5.33 of tax" do
          expect(amounts(payload.body)).to eq([33.33, -6.67])
          expect(payload.body["txnTaxDetail"]["totalTax"]).to eq(5.33)
        end
      end

      context "with a prorated termination credit note (memo 2414)" do
        let(:item_amount) { BigDecimal("45054.09677") }
        let(:precise_coupons_adjustment_amount_cents) { BigDecimal("9010.81935") }
        let(:taxes_amount_cents) { 7_209 }
        let(:total_amount_cents) { 43_252 }

        it "sends 450.54, -90.11 and 72.09 of tax" do
          expect(amounts(payload.body)).to eq([450.54, -90.11])
          expect(payload.body["txnTaxDetail"]["totalTax"]).to eq(72.09)
        end
      end
    end

    context "without tax" do
      let(:taxes_amount_cents) { 0 }
      let(:total_amount_cents) { 2_700 }

      it "sends a zero tax on the tax mapping" do
        expect(payload.body["txnTaxDetail"]).to eq("txnTaxCodeRef" => {"value" => "TAX-0"}, "totalTax" => 0)
      end
    end

    context "without a coupon" do
      let(:precise_coupons_adjustment_amount_cents) { 0 }
      let(:total_amount_cents) { 3_270 }

      it "sends no coupon line" do
        expect(amounts(payload.body)).to eq([20, 10])
      end
    end

    context "without a coupon mapping" do
      let(:mappings) { [tax_mapping, subscription_mapping, api_mapping] }

      it { expect_failure("invalid_mapping") }
    end

    context "without a tax mapping" do
      let(:mappings) { [subscription_mapping, coupon_mapping, api_mapping] }

      it { expect_failure("invalid_mapping") }
    end

    context "when the tax code of the mapping now has a rate" do
      before { tax_code.update!(tax_rate: 8.375) }

      it { expect_failure("tax_rate_must_be_zero") }
    end

    context "with a 22-character credit note number" do
      let(:invoice_number) { "LAGO-ABCDEFGHIJK" }

      it "leaves the number to QuickBooks and keeps the Lago number in the customer memo" do
        expect(payload.body).not_to have_key("docNumber")
        expect(payload.body["customerMemo"]).to eq("value" => "Credit note LAGO-ABCDEFGHIJK-CN001")
      end
    end

    context "with a currency of more than two decimals" do
      let(:currency) { "KWD" }

      it { expect_failure("unsupported_currency") }
    end

    context "when the total differs from the lines plus tax" do
      let(:total_amount_cents) { 2_971 }

      it { expect_failure("amount_mismatch") }

      context "when the invoice was voided after the note was issued" do
        before { invoice.update!(status: :voided, voided_at: credit_note.created_at + 1.hour) }

        it { expect_failure("amount_mismatch") }
      end
    end
  end

  describe "#offset_payment_body" do
    before { credit_note.update!(offset_amount_cents: 1_234) }

    it "applies the credit memo to the invoice with a zero-amount payment" do
      expect(payload.offset_payment_body(credit_memo_id: "2389", invoice_id: "2383")).to eq(
        "CustomerRef" => {"value" => integration_customer.external_customer_id},
        "TotalAmt" => 0,
        "TxnDate" => "2026-12-03",
        "PrivateNote" => "Lago Credit Note Offset: #{credit_note.id}",
        "Line" => [
          {"Amount" => 12.34, "LinkedTxn" => [{"TxnId" => "2383", "TxnType" => "Invoice"}]},
          {"Amount" => 12.34, "LinkedTxn" => [{"TxnId" => "2389", "TxnType" => "CreditMemo"}]}
        ]
      )
    end
  end

  describe "split between a credit memo and a refund receipt" do
    let(:account_mapping) do
      create(:quickbooks_collection_mapping, integration:, mapping_type: :account, settings: {external_id: "35"})
    end
    let(:mappings) { [tax_mapping, subscription_mapping, coupon_mapping, api_mapping, account_mapping] }

    def totals(document)
      lines = document["line"].sum(BigDecimal("0")) { |line| BigDecimal(line["amount"].to_s) }
      [lines, BigDecimal(document["txnTaxDetail"]["totalTax"].to_s)]
    end

    context "with a credit and a refund" do
      # Refund tax: 270 * 1000 / 2970 = 90.9, rounded to 91; memo tax 270 - 91 = 179.
      # Refund subtotal 1000 - 91 = 909: lines 2000, 1000, -300 times 909 / 2700 give 673.33, 336.67, -101,
      # rounded to 673, 337, -101 to sum to 909; memo lines 1327, 663, -199 (sum 1791 + 179 = 1970).
      before { credit_note.update!(credit_amount_cents: 1_970, refund_amount_cents: 1_000) }

      it "gives each document its share of the lines and the tax, adding up to the credit note" do
        credit_memo = payload.body
        refund_receipt = payload.refund_receipt_body

        expect(totals(credit_memo)).to eq([BigDecimal("17.91"), BigDecimal("1.79")])
        expect(totals(refund_receipt)).to eq([BigDecimal("9.09"), BigDecimal("0.91")])
        expect(credit_memo["line"].map { |line| line["amount"] }).to eq([13.27, 6.63, -1.99])
        expect(refund_receipt["line"].map { |line| line["amount"] }).to eq([6.73, 3.37, -1.01])
        expect(refund_receipt).to include(
          "privateNote" => "Lago Credit Note Refund: #{credit_note.id}",
          "requestId" => "#{credit_note.id}-refund",
          "depositToAccountRef" => {"value" => "35"}
        )
      end
    end

    context "with a refund only" do
      before { credit_note.update!(credit_amount_cents: 0, refund_amount_cents: 2_970) }

      it "puts everything on the refund receipt" do
        expect(totals(payload.refund_receipt_body)).to eq([27, BigDecimal("2.7")])
      end
    end

    describe "refund account" do
      let(:other_billing_entity) { create(:billing_entity, organization:) }
      let(:account_mappings) { [] }
      let(:mappings) { [tax_mapping, subscription_mapping, coupon_mapping, api_mapping, *account_mappings] }

      before { credit_note.update!(credit_amount_cents: 0, refund_amount_cents: 2_970) }

      def account_mapping_for(mapping_type, external_id, billing_entity: nil)
        create(:quickbooks_collection_mapping, integration:, billing_entity:, mapping_type:, settings: {external_id:})
      end

      def refund_account_id
        payload.refund_receipt_body["depositToAccountRef"]["value"]
      end

      def expect_refund_account_missing
        expect { payload.refund_receipt_body }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq("refund_account_missing") }
      end

      context "with a refund account and a deposit account" do
        let(:account_mappings) { [account_mapping_for(:account, "35"), account_mapping_for(:refund_account, "36")] }

        it "refunds from the refund account" do
          expect(refund_account_id).to eq("36")
        end
      end

      context "with a billing entity deposit account and an organization refund account" do
        let(:account_mappings) do
          [account_mapping_for(:account, "35", billing_entity:), account_mapping_for(:refund_account, "36")]
        end

        it "refunds from the account of the credit note's billing entity" do
          expect(refund_account_id).to eq("35")
        end
      end

      context "with a refund account for the billing entity and for the organization" do
        let(:account_mappings) do
          [account_mapping_for(:refund_account, "36"), account_mapping_for(:refund_account, "37", billing_entity:)]
        end

        it "refunds from the billing entity's refund account" do
          expect(refund_account_id).to eq("37")
        end
      end

      context "with a refund account for another billing entity only" do
        let(:account_mappings) do
          [account_mapping_for(:account, "35"), account_mapping_for(:refund_account, "38", billing_entity: other_billing_entity)]
        end

        it "ignores it and refunds from the organization deposit account" do
          expect(refund_account_id).to eq("35")
        end
      end

      context "with a fallback item and no account mapping" do
        let(:account_mappings) { [account_mapping_for(:fallback_item, "77")] }

        it "refuses the refund receipt instead of sending an item id as the account" do
          expect_refund_account_missing
        end
      end

      context "without an account mapping" do
        it "refuses the refund receipt" do
          expect_refund_account_missing
        end
      end
    end
  end
end
