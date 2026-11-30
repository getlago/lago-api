# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Invoices::Payloads::Quickbooks do
  subject(:payload) { described_class.new(integration_customer:, invoice:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { create(:billing_entity, organization:) }
  let(:customer) { create(:customer, organization:, billing_entity:, currency:) }
  let(:integration) { create(:quickbooks_integration, organization:) }
  let(:integration_customer) { create(:quickbooks_customer, customer:, integration:) }

  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:) }
  let(:api_metric) { create(:billable_metric, organization:, name: "API calls") }
  let(:storage_metric) { create(:billable_metric, organization:, name: "Storage") }
  let(:api_charge) { create(:standard_charge, plan:, organization:, billable_metric: api_metric) }
  let(:storage_charge) { create(:standard_charge, plan:, organization:, billable_metric: storage_metric) }

  let(:currency) { "USD" }
  let(:fees_amount_cents) { 14_000 }
  let(:progressive_billing_credit_amount_cents) { 2_000 }
  let(:coupons_amount_cents) { 1_000 }
  let(:taxes_amount_cents) { 1_100 }
  let(:credit_notes_amount_cents) { 1_500 }
  let(:prepaid_credit_amount_cents) { 600 }
  let(:prepaid_granted_credit_amount_cents) { 100 }
  let(:prepaid_purchased_credit_amount_cents) { 500 }
  let(:total_amount_cents) do
    fees_amount_cents - progressive_billing_credit_amount_cents - coupons_amount_cents +
      taxes_amount_cents - credit_notes_amount_cents - prepaid_credit_amount_cents
  end
  let(:number) { nil }
  let(:invoice) do
    create(
      :invoice,
      customer:,
      organization:,
      billing_entity:,
      currency:,
      number:,
      issuing_date: Date.new(2026, 11, 1),
      payment_due_date: Date.new(2026, 12, 1),
      purchase_order_number: "PO-42",
      fees_amount_cents:,
      progressive_billing_credit_amount_cents:,
      coupons_amount_cents:,
      taxes_amount_cents:,
      credit_notes_amount_cents:,
      prepaid_credit_amount_cents:,
      prepaid_granted_credit_amount_cents:,
      prepaid_purchased_credit_amount_cents:,
      total_amount_cents:
    )
  end

  let(:fee_time) { Time.zone.parse("2026-11-01 10:00:00") }
  let(:subscription_fee) do
    create(:fee, invoice:, subscription:, units: 1, amount_cents: 10_000, precise_unit_amount: 100, amount_currency: currency, created_at: fee_time)
  end
  let(:api_fee) do
    create(
      :charge_fee,
      invoice:,
      subscription:,
      charge: api_charge,
      units: 1_500,
      amount_cents: 3_000,
      precise_unit_amount: 0.02,
      amount_currency: currency,
      invoice_display_name: "API calls",
      created_at: fee_time + 1.second
    )
  end
  let(:storage_fee) do
    create(
      :charge_fee,
      invoice:,
      subscription:,
      charge: storage_charge,
      units: 7,
      amount_cents: 1_000,
      precise_unit_amount: BigDecimal("1.4285714"),
      amount_currency: currency,
      invoice_display_name: "Storage",
      created_at: fee_time + 2.seconds
    )
  end
  let(:fees) { [subscription_fee, api_fee, storage_fee] }

  let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: "0", external_id: "TAX-0") }
  let(:tax_mapping) do
    tax_code
    create(:quickbooks_collection_mapping, integration:, mapping_type: :tax, settings: {external_id: "TAX-0"})
  end
  let(:subscription_mapping) do
    create(:quickbooks_collection_mapping, integration:, mapping_type: :subscription_fee, settings: {external_id: "QB-SUB"})
  end
  let(:prepaid_credit_mapping) do
    create(:quickbooks_collection_mapping, integration:, mapping_type: :prepaid_credit, settings: {external_id: "QB-CREDIT"})
  end
  let(:coupon_mapping) do
    create(:quickbooks_collection_mapping, integration:, mapping_type: :coupon, settings: {external_id: "QB-COUPON"})
  end
  let(:credit_note_mapping) do
    create(:quickbooks_collection_mapping, integration:, mapping_type: :credit_note, settings: {external_id: "QB-CN"})
  end
  let(:api_mapping) do
    create(:quickbooks_mapping, integration:, mappable: api_metric, settings: {external_id: "QB-API"})
  end
  let(:storage_mapping) do
    create(:quickbooks_mapping, integration:, mappable: storage_metric, settings: {external_id: "QB-STORAGE"})
  end
  let(:mappings) do
    [tax_mapping, subscription_mapping, prepaid_credit_mapping, coupon_mapping, credit_note_mapping, api_mapping, storage_mapping]
  end

  let(:subscription_line) { qb_line("QB-SUB", "Subscription", "1", "100.00", "100.00") }

  before do
    mappings
    fees
  end

  def qb_line(item_id, description, qty, unit_price, amount, tax_code: "TAX")
    {
      "DetailType" => "SalesItemLineDetail",
      "Amount" => amount,
      "Description" => description,
      "SalesItemLineDetail" => {
        "ItemRef" => {"value" => item_id},
        "Qty" => qty,
        "UnitPrice" => unit_price,
        "TaxCodeRef" => {"value" => tax_code}
      }
    }
  end

  def expected_body(lines:, total_tax: "0.00", tax_code_id: "TAX-0")
    {
      "Id" => "145",
      "SyncToken" => "3",
      "CustomerRef" => {"value" => integration_customer.external_customer_id},
      "DocNumber" => invoice.number,
      "TxnDate" => "2026-11-01",
      "DueDate" => "2026-12-01",
      "CurrencyRef" => {"value" => currency},
      "PrivateNote" => "Lago Invoice: #{invoice.id}",
      "Line" => lines,
      "TxnTaxDetail" => {"TxnTaxCodeRef" => {"value" => tax_code_id}, "TotalTax" => total_tax}
    }
  end

  # Lines plus tax equal the invoice total, and Qty x UnitPrice equals Amount on every line, in decimal units.
  def expect_balanced_lines(body)
    lines = body["Line"]
    scale = 10**Money::Currency.new(currency).exponent

    total = lines.sum(BigDecimal("0")) { |line| BigDecimal(line["Amount"]) } + BigDecimal(body["TxnTaxDetail"]["TotalTax"])
    expect(total * scale).to eq(invoice.total_amount_cents)
    expect(body["TxnTaxDetail"]["TxnTaxCodeRef"]).to eq("value" => "TAX-0")
    lines.each do |line|
      detail = line["SalesItemLineDetail"]
      expect(BigDecimal(detail["Qty"]) * BigDecimal(detail["UnitPrice"])).to eq(BigDecimal(line["Amount"]))
    end
  end

  def expect_failure(code)
    expect { body }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq(code) }
  end

  def expect_invalid_mapping
    expect_failure("invalid_mapping")
  end

  describe "#update_body" do
    subject(:body) { payload.update_body(id: "145", sync_token: "3") }

    context "with the worked example" do
      it "returns the fee and credit lines, one invoice-level tax and the invoice total" do
        expect(body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-API", "API calls", "1500", "0.02", "30.00"),
              qb_line("QB-STORAGE", "Storage (7 units at 1.4285714 each)", "1", "10.00", "10.00"),
              qb_line("QB-CREDIT", "Usage already billed", "1", "-20.00", "-20.00"),
              qb_line("QB-COUPON", "Coupons", "1", "-10.00", "-10.00"),
              qb_line("QB-CREDIT", "Prepaid credit", "1", "-6.00", "-6.00", tax_code: "NON"),
              qb_line("QB-CN", "Credit notes", "1", "-15.00", "-15.00", tax_code: "NON")
            ],
            total_tax: "11.00"
          )
        )
        expect_balanced_lines(body)
      end
    end

    context "without tax" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "sends a zero tax on the tax mapping" do
        expect(body).to eq(expected_body(lines: [subscription_line]))
        expect_balanced_lines(body)
      end
    end

    context "with units not divisible to the cent" do
      let(:fees_amount_cents) { 1_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [storage_fee] }

      it "sends one unit at the fee amount and the units in the description" do
        expect(body).to eq(
          expected_body(
            lines: [
              qb_line("QB-STORAGE", "Storage (7 units at 1.4285714 each)", "1", "10.00", "10.00")
            ]
          )
        )
        expect_balanced_lines(body)
      end
    end

    context "with fractional units dividing the amount to the cent" do
      let(:fees_amount_cents) { 1_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:storage_fee) do
        create(
          :charge_fee,
          invoice:,
          subscription:,
          charge: storage_charge,
          units: BigDecimal("0.5"),
          amount_cents: 1_000,
          precise_unit_amount: 20,
          amount_currency: currency,
          invoice_display_name: "Storage",
          created_at: fee_time
        )
      end
      let(:fees) { [storage_fee] }

      it "sends the units as a plain decimal quantity" do
        expect(body["Line"]).to eq(
          [
            qb_line("QB-STORAGE", "Storage", "0.5", "20.00", "10.00")
          ]
        )
        expect_balanced_lines(body)
      end
    end

    context "with a coupon and tax" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 1_000 }
      let(:taxes_amount_cents) { 900 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "sends the coupon as a negative taxable line and the tax on the invoice" do
        expect(body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-COUPON", "Coupons", "1", "-10.00", "-10.00")
            ],
            total_tax: "9.00"
          )
        )
        expect_balanced_lines(body)
      end
    end

    context "with progressive billing" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 2_000 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "sends the usage already billed as a negative line on the prepaid credit mapping" do
        expect(body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CREDIT", "Usage already billed", "1", "-20.00", "-20.00")
            ]
          )
        )
        expect_balanced_lines(body)
      end
    end

    context "with consumed wallet credits" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 600 }
      let(:fees) { [subscription_fee] }

      let(:prepaid_credit_line) do
        qb_line("QB-CREDIT", "Prepaid credit", "1", "-6.00", "-6.00", tax_code: "NON")
      end

      it "sends paid and free credits on one negative line" do
        expect(body).to eq(expected_body(lines: [subscription_line, prepaid_credit_line]))
        expect_balanced_lines(body)
      end

      context "when the prepaid split columns are nil" do
        let(:prepaid_granted_credit_amount_cents) { nil }
        let(:prepaid_purchased_credit_amount_cents) { nil }

        it "sends the same single line" do
          expect(body).to eq(expected_body(lines: [subscription_line, prepaid_credit_line]))
          expect_balanced_lines(body)
        end
      end
    end

    context "with a zero total" do
      let(:fees_amount_cents) { 0 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:subscription_fee) do
        create(:fee, invoice:, subscription:, units: 1, amount_cents: 0, precise_unit_amount: 0, amount_currency: currency, created_at: fee_time)
      end
      let(:storage_fee) do
        create(
          :charge_fee,
          invoice:,
          subscription:,
          charge: storage_charge,
          units: 0,
          amount_cents: 0,
          precise_unit_amount: 0,
          amount_currency: currency,
          invoice_display_name: "Storage",
          created_at: fee_time + 1.second
        )
      end
      let(:fees) { [subscription_fee, storage_fee] }

      it "keeps the zero-amount fee lines, zero units on one unit" do
        expect(body).to eq(
          expected_body(
            lines: [
              qb_line("QB-SUB", "Subscription", "1", "0.00", "0.00"),
              qb_line("QB-STORAGE", "Storage (0 units at 0 each)", "1", "0.00", "0.00")
            ]
          )
        )
        expect_balanced_lines(body)
      end
    end

    context "with a zero-decimal currency" do
      let(:currency) { "JPY" }
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 1_000 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "sends whole amounts without decimals" do
        expect(body).to eq(
          expected_body(lines: [qb_line("QB-SUB", "Subscription", "1", "10000", "10000")], total_tax: "1000")
        )
        expect_balanced_lines(body)
      end
    end

    context "with credit notes" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 1_500 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "sends one negative non-taxable credit notes line and expects the invoice total" do
        expect(body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CN", "Credit notes", "1", "-15.00", "-15.00", tax_code: "NON")
            ]
          )
        )
        expect(invoice.total_amount_cents).to eq(8_500)
        expect_balanced_lines(body)
      end

      context "without a credit note mapping" do
        let(:credit_note_mapping) { nil }

        it { expect_invalid_mapping }
      end
    end

    context "with tax and prepaid credits" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 2_000 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 5_000 }
      let(:fees) { [subscription_fee] }

      it "flags the fee TAX and the prepaid credits NON" do
        expect(body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CREDIT", "Prepaid credit", "1", "-50.00", "-50.00", tax_code: "NON")
            ],
            total_tax: "20.00"
          )
        )
        expect(invoice.total_amount_cents).to eq(7_000)
        expect_balanced_lines(body)
      end
    end

    context "with tax, a coupon, prepaid credits and credit notes" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 1_000 }
      let(:taxes_amount_cents) { 1_800 }
      let(:credit_notes_amount_cents) { 1_500 }
      let(:prepaid_credit_amount_cents) { 3_000 }
      let(:fees) { [subscription_fee] }

      it "flags the fee and the coupon TAX, the prepaid credits and the credit notes NON" do
        expect(body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-COUPON", "Coupons", "1", "-10.00", "-10.00"),
              qb_line("QB-CREDIT", "Prepaid credit", "1", "-30.00", "-30.00", tax_code: "NON"),
              qb_line("QB-CN", "Credit notes", "1", "-15.00", "-15.00", tax_code: "NON")
            ],
            total_tax: "18.00"
          )
        )
        expect(invoice.total_amount_cents).to eq(6_300)
        expect_balanced_lines(body)
      end
    end

    context "with a one-off add-on fee" do
      let(:add_on) { create(:add_on, organization:, name: "Setup", invoice_display_name: "Setup") }
      let(:add_on_mapping) { create(:quickbooks_mapping, integration:, mappable: add_on, settings: {external_id: "QB-SETUP"}) }
      let(:add_on_fee) do
        create(:one_off_fee, invoice:, add_on:, units: 2, amount_cents: 5_000, precise_unit_amount: 25, amount_currency: currency, created_at: fee_time)
      end
      let(:mappings) { [tax_mapping, add_on_mapping] }
      let(:fees_amount_cents) { 5_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [add_on_fee] }

      it "sends the fee on the add-on item" do
        expect(body["Line"]).to eq(
          [
            qb_line("QB-SETUP", "Setup", "2", "25.00", "50.00")
          ]
        )
        expect_balanced_lines(body)
      end
    end

    context "with a wallet top-up" do
      let(:credit_fee) do
        create(
          :credit_fee,
          invoice:,
          units: 10,
          amount_cents: 1_000,
          precise_unit_amount: 1,
          amount_currency: currency,
          invoice_display_name: "Credits",
          created_at: fee_time
        )
      end
      let(:fees_amount_cents) { 1_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [credit_fee] }

      it "sends the purchased credits as a positive line on the prepaid credit item" do
        expect(body["Line"]).to eq(
          [
            qb_line("QB-CREDIT", "Credits", "10", "1.00", "10.00")
          ]
        )
        expect_balanced_lines(body)
      end
    end

    context "with a grouped charge fee" do
      let(:api_fee) do
        create(
          :charge_fee,
          invoice:,
          subscription:,
          charge: api_charge,
          units: 1_500,
          amount_cents: 3_000,
          precise_unit_amount: 0.02,
          amount_currency: currency,
          invoice_display_name: "API calls",
          grouped_by: {"region" => "eu"},
          created_at: fee_time + 1.second
        )
      end

      it "appends the group to the description" do
        expect(body["Line"].second["Description"]).to eq("API calls • eu")
      end
    end

    context "when the billing entity has its own tax mapping" do
      let(:billing_entity_tax_mapping) do
        create(:integration_item, integration:, item_type: :tax, tax_rate: "0", external_id: "TAX-BE")
        create(:quickbooks_collection_mapping, integration:, billing_entity:, mapping_type: :tax, settings: {external_id: "TAX-BE"})
      end
      let(:mappings) { super() + [billing_entity_tax_mapping] }

      it "uses the billing entity mapping over the organization one" do
        expect(body["TxnTaxDetail"]).to eq("TxnTaxCodeRef" => {"value" => "TAX-BE"}, "TotalTax" => "11.00")
      end
    end

    context "when a fee item is not mapped" do
      let(:storage_mapping) { nil }

      it { expect_invalid_mapping }

      context "with a fallback item" do
        let(:fallback_mapping) do
          create(:quickbooks_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "QB-FALLBACK"})
        end
        let(:mappings) { super() + [fallback_mapping] }

        it "sends the fee on the fallback item" do
          expect(body["Line"].third.dig("SalesItemLineDetail", "ItemRef")).to eq("value" => "QB-FALLBACK")
        end
      end
    end

    context "without a tax mapping" do
      let(:tax_mapping) { nil }
      let(:taxes_amount_cents) { 0 }

      it { expect_invalid_mapping }
    end

    context "without a coupon mapping" do
      let(:coupon_mapping) { nil }

      it { expect_invalid_mapping }

      context "when the invoice has no coupon" do
        let(:coupons_amount_cents) { 0 }

        it "sends no coupon line" do
          expect(body["Line"].map { |line| line["Description"] }).not_to include("Coupons")
        end
      end
    end

    context "without a prepaid credit mapping" do
      let(:prepaid_credit_mapping) { nil }
      let(:fees) { [subscription_fee] }
      let(:fees_amount_cents) { 10_000 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 0 }

      context "with progressive billing" do
        let(:progressive_billing_credit_amount_cents) { 2_000 }
        let(:prepaid_credit_amount_cents) { 0 }

        it { expect_invalid_mapping }
      end

      context "with consumed wallet credits" do
        let(:progressive_billing_credit_amount_cents) { 0 }
        let(:prepaid_credit_amount_cents) { 600 }

        it { expect_invalid_mapping }
      end
    end

    context "with a currency of more than two decimals" do
      let(:currency) { "KWD" }

      it { expect_failure("unsupported_currency") }
    end

    context "with a currency whose subunit is not a power of ten" do
      let(:currency) { "MRO" }

      it { expect_failure("unsupported_currency") }
    end

    context "with a 22-character invoice number" do
      let(:number) { "INV-2026-11-000000-001" }

      it { expect_failure("document_number_too_long") }
    end

    context "with a 21-character invoice number" do
      let(:number) { "INV-2026-11-00000-001" }

      it "sends the number" do
        expect(body["DocNumber"]).to eq("INV-2026-11-00000-001")
      end
    end

    context "when the tax code of the mapping now has a rate" do
      before { tax_code.update!(tax_rate: 8.375) }

      it { expect_failure("tax_rate_must_be_zero") }
    end

    context "when the tax code of the mapping no longer exists" do
      before { tax_code.destroy! }

      it { expect_failure("tax_code_not_found") }
    end

    context "when the invoice total differs from the lines plus tax" do
      let(:total_amount_cents) { 9_900 }

      it { expect_failure("amount_mismatch") }
    end

    context "with credit notes and an invoice total that differs from the lines plus tax" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 0 }
      let(:credit_notes_amount_cents) { 1_500 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:total_amount_cents) { 8_400 }
      let(:fees) { [subscription_fee] }

      it { expect_failure("amount_mismatch") }
    end

    context "when the lines plus tax do not add up to the expected total" do
      let(:subscription_fee) do
        create(:fee, invoice:, subscription:, units: 1, amount_cents: 10_001, precise_unit_amount: 100.01, amount_currency: currency, created_at: fee_time)
      end

      it { expect_failure("amount_mismatch") }
    end

    context "with several check failures" do
      context "with a three-decimal currency, a 22-character number and no tax mapping" do
        let(:currency) { "KWD" }
        let(:number) { "INV-2026-11-000000-001" }
        let(:tax_mapping) { nil }

        it { expect_failure("unsupported_currency") }
      end

      context "with a 22-character number and no tax mapping" do
        let(:number) { "INV-2026-11-000000-001" }
        let(:tax_mapping) { nil }

        it { expect_failure("document_number_too_long") }
      end

      context "with no tax mapping and amounts that do not add up" do
        let(:tax_mapping) { nil }
        let(:fees_amount_cents) { 14_100 }

        it { expect_failure("invalid_mapping") }
      end

      context "with a tax code that has a rate and amounts that do not add up" do
        let(:fees_amount_cents) { 14_100 }

        before { tax_code.update!(tax_rate: 8.375) }

        it { expect_failure("tax_rate_must_be_zero") }
      end

      context "with an unmapped coupon line and a tax code that has a rate" do
        let(:coupon_mapping) { nil }

        before { tax_code.update!(tax_rate: 8.375) }

        it { expect_invalid_mapping }
      end
    end
  end

  describe "#create_body" do
    subject(:body) { payload.create_body }

    it "returns the create-invoice input without tax fields, from the pre-tax lines of the update" do
      expect(body).to eq(
        "customerRef" => {"value" => integration_customer.external_customer_id},
        "txnDate" => "2026-11-01",
        "dueDate" => "2026-12-01",
        "docNumber" => invoice.number,
        "currencyRef" => {"value" => "USD"},
        "line" => [
          create_line("QB-SUB", "Subscription", "1", "100.00", "100.00"),
          create_line("QB-API", "API calls", "1500", "0.02", "30.00"),
          create_line("QB-STORAGE", "Storage (7 units at 1.4285714 each)", "1", "10.00", "10.00"),
          create_line("QB-CREDIT", "Usage already billed", "1", "-20.00", "-20.00"),
          create_line("QB-COUPON", "Coupons", "1", "-10.00", "-10.00")
        ]
      )

      update_lines = payload.update_body(id: "145", sync_token: "0")["Line"]
      expect(body["line"].map { |line| line["amount"] }).to eq(update_lines.first(5).map { |line| line["Amount"] })
    end

    context "when the prepaid credits cover the tax" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 1_000 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 11_000 }
      let(:fees) { [subscription_fee] }

      it "creates with the fee only and updates with the prepaid credits and the tax" do
        expect(invoice.total_amount_cents).to eq(0)
        expect(body["line"]).to eq([create_line("QB-SUB", "Subscription", "1", "100.00", "100.00")])

        update_body = payload.update_body(id: "145", sync_token: "3")
        expect(update_body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CREDIT", "Prepaid credit", "1", "-110.00", "-110.00", tax_code: "NON")
            ],
            total_tax: "10.00"
          )
        )
        expect_balanced_lines(update_body)
      end
    end

    context "when the credit notes cover the tax" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 1_000 }
      let(:credit_notes_amount_cents) { 11_000 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "creates with the fee only and updates with the credit notes and the tax" do
        expect(invoice.total_amount_cents).to eq(0)
        expect(body["line"]).to eq([create_line("QB-SUB", "Subscription", "1", "100.00", "100.00")])

        update_body = payload.update_body(id: "145", sync_token: "3")
        expect(update_body).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CN", "Credit notes", "1", "-110.00", "-110.00", tax_code: "NON")
            ],
            total_tax: "10.00"
          )
        )
        expect_balanced_lines(update_body)
      end
    end

    context "when the invoice fails a check" do
      let(:total_amount_cents) { 9_900 }

      it { expect_failure("amount_mismatch") }
    end

    def create_line(item_id, description, qty, unit_price, amount)
      {
        "detailType" => "SalesItemLineDetail",
        "amount" => amount,
        "description" => description,
        "salesItemLineDetail" => {"itemRef" => {"value" => item_id}, "qty" => qty, "unitPrice" => unit_price}
      }
    end
  end

  describe "#pre_tax_total" do
    it "returns the sum of the fee, usage already billed and coupon lines in currency units" do
      expect(payload.pre_tax_total).to eq(BigDecimal("110.00"))
    end

    context "with a zero-decimal currency" do
      let(:currency) { "JPY" }
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 1_000 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "returns whole units" do
        expect(payload.pre_tax_total).to eq(BigDecimal("10000"))
      end
    end
  end

  describe "#created_invoice?" do
    let(:record) do
      {
        "Id" => "145",
        "SyncToken" => "0",
        "CustomerRef" => {"value" => integration_customer.external_customer_id},
        "TxnDate" => "2026-11-01",
        "TotalAmt" => 110.0
      }
    end

    it "matches a note-less invoice on the same customer, date and pre-tax total" do
      expect(payload.created_invoice?(record)).to be(true)
    end

    it "matches a total sent as a string" do
      expect(payload.created_invoice?(record.merge("TotalAmt" => "110.00"))).to be(true)
    end

    it "refuses an invoice with a note" do
      expect(payload.created_invoice?(record.merge("PrivateNote" => "Imported"))).to be(false)
    end

    it "refuses another customer" do
      expect(payload.created_invoice?(record.merge("CustomerRef" => {"value" => "other"}))).to be(false)
    end

    it "refuses another date" do
      expect(payload.created_invoice?(record.merge("TxnDate" => "2026-11-02"))).to be(false)
    end

    it "refuses another total" do
      expect(payload.created_invoice?(record.merge("TotalAmt" => 99.99))).to be(false)
    end

    it "refuses the invoice total" do
      expect(invoice.total_amount_cents).to eq(10_000)
      expect(payload.created_invoice?(record.merge("TotalAmt" => 100.0))).to be(false)
    end

    it "refuses a record without a total" do
      expect(payload.created_invoice?(record.except("TotalAmt"))).to be(false)
    end
  end

  describe "#private_note" do
    it "names the Lago invoice" do
      expect(payload.private_note).to eq("Lago Invoice: #{invoice.id}")
    end
  end
end
