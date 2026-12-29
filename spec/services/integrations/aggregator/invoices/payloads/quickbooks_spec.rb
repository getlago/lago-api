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

  let(:subscription_line) { qb_line("QB-SUB", "Subscription", 1, 100, 100) }

  before do
    mappings
    fees
  end

  def qb_line(item_id, description, qty, unit_price, amount, tax_code: "TAX")
    {
      "detailType" => "SalesItemLineDetail",
      "amount" => amount,
      "description" => description,
      "salesItemLineDetail" => {
        "itemRef" => {"value" => item_id},
        "qty" => qty,
        "unitPrice" => unit_price,
        "taxCodeRef" => {"value" => tax_code}
      }
    }
  end

  def expected_body(lines:, total_tax: 0, tax_code_id: "TAX-0")
    {
      "customerRef" => {"value" => integration_customer.external_customer_id},
      "txnDate" => "2026-11-01",
      "dueDate" => "2026-12-01",
      "docNumber" => invoice.number,
      "customerMemo" => {"value" => "Invoice #{invoice.number}"},
      "currencyRef" => {"value" => currency},
      "privateNote" => "Lago Invoice: #{invoice.id}",
      "requestId" => invoice.id,
      "line" => lines,
      "txnTaxDetail" => {"txnTaxCodeRef" => {"value" => tax_code_id}, "totalTax" => total_tax}
    }
  end

  # Lines plus tax equal the invoice total, and qty x unitPrice equals amount on every line, in decimal units.
  def expect_balanced_lines(body)
    lines = body["line"]
    scale = 10**Money::Currency.new(currency).exponent

    total = lines.sum(BigDecimal("0")) { |line| decimal(line["amount"]) } + decimal(body["txnTaxDetail"]["totalTax"])
    expect(total * scale).to eq(invoice.total_amount_cents)
    expect(body["txnTaxDetail"]["txnTaxCodeRef"]).to eq("value" => "TAX-0")
    lines.each do |line|
      detail = line["salesItemLineDetail"]
      expect(decimal(detail["qty"]) * decimal(detail["unitPrice"])).to eq(decimal(line["amount"]))
    end
  end

  def decimal(number)
    BigDecimal(number.to_s)
  end

  # The body as Nango receives it: a BigDecimal would come back as a string.
  def sent(body)
    JSON.parse(body.to_json)
  end

  def expect_failure(code)
    expect { body }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq(code) }
  end

  def expect_invalid_mapping
    expect_failure("invalid_mapping")
  end

  describe "#body" do
    subject(:body) { payload.body }

    context "with the worked example" do
      it "returns the fee and credit lines, one invoice-level tax and the invoice total" do
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-API", "API calls", 1500, 0.02, 30),
              qb_line("QB-STORAGE", "Storage (7 units at 1.4285714 each)", 1, 10, 10),
              qb_line("QB-CREDIT", "Usage already billed", 1, -20, -20),
              qb_line("QB-COUPON", "Coupons", 1, -10, -10),
              qb_line("QB-CREDIT", "Prepaid credit", 1, -6, -6, tax_code: "NON"),
              qb_line("QB-CN", "Credit notes", 1, -15, -15, tax_code: "NON")
            ],
            total_tax: 11
          )
        )
        expect_balanced_lines(body)
      end

      it "sends the amounts, quantities, unit prices and the tax as JSON numbers" do
        numbers = body["line"].flat_map do |line|
          [line["amount"], line.dig("salesItemLineDetail", "qty"), line.dig("salesItemLineDetail", "unitPrice")]
        end
        numbers << body.dig("txnTaxDetail", "totalTax")

        expect(numbers).to all(be_a(Integer).or(be_a(Float)))
        expect(body.to_json).to include('"qty":1500', '"unitPrice":0.02', '"amount":-20', '"totalTax":11')
      end
    end

    context "with a tax in cents" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 777 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 0 }
      let(:fees) { [subscription_fee] }

      it "sends the tax as the exact decimal number" do
        expect(sent(body)).to eq(expected_body(lines: [subscription_line], total_tax: 7.77))
        expect(body.to_json).to include('"totalTax":7.77')
        expect(invoice.total_amount_cents).to eq(10_777)
        expect_balanced_lines(body)
      end
    end

    context "when the prepaid credits cover the tax" do
      let(:fees_amount_cents) { 10_000 }
      let(:progressive_billing_credit_amount_cents) { 0 }
      let(:coupons_amount_cents) { 0 }
      let(:taxes_amount_cents) { 1_000 }
      let(:credit_notes_amount_cents) { 0 }
      let(:prepaid_credit_amount_cents) { 11_000 }
      let(:fees) { [subscription_fee] }

      it "sends the fee, the prepaid credits and the tax in the same body" do
        expect(invoice.total_amount_cents).to eq(0)
        expect(sent(body)).to eq(
          expected_body(
            lines: [subscription_line, qb_line("QB-CREDIT", "Prepaid credit", 1, -110, -110, tax_code: "NON")],
            total_tax: 10
          )
        )
        expect_balanced_lines(body)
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

      it "sends the fee, the credit notes and the tax in the same body" do
        expect(invoice.total_amount_cents).to eq(0)
        expect(sent(body)).to eq(
          expected_body(
            lines: [subscription_line, qb_line("QB-CN", "Credit notes", 1, -110, -110, tax_code: "NON")],
            total_tax: 10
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
        expect(sent(body)).to eq(expected_body(lines: [subscription_line]))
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
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              qb_line("QB-STORAGE", "Storage (7 units at 1.4285714 each)", 1, 10, 10)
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
        expect(sent(body)["line"]).to eq(
          [
            qb_line("QB-STORAGE", "Storage", 0.5, 20, 10)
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
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-COUPON", "Coupons", 1, -10, -10)
            ],
            total_tax: 9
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
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CREDIT", "Usage already billed", 1, -20, -20)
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
        qb_line("QB-CREDIT", "Prepaid credit", 1, -6, -6, tax_code: "NON")
      end

      it "sends paid and free credits on one negative line" do
        expect(sent(body)).to eq(expected_body(lines: [subscription_line, prepaid_credit_line]))
        expect_balanced_lines(body)
      end

      context "when the prepaid split columns are nil" do
        let(:prepaid_granted_credit_amount_cents) { nil }
        let(:prepaid_purchased_credit_amount_cents) { nil }

        it "sends the same single line" do
          expect(sent(body)).to eq(expected_body(lines: [subscription_line, prepaid_credit_line]))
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
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              qb_line("QB-SUB", "Subscription", 1, 0, 0),
              qb_line("QB-STORAGE", "Storage (0 units at 0 each)", 1, 0, 0)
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
        expect(sent(body)).to eq(
          expected_body(lines: [qb_line("QB-SUB", "Subscription", 1, 10000, 10000)], total_tax: 1000)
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
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CN", "Credit notes", 1, -15, -15, tax_code: "NON")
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
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-CREDIT", "Prepaid credit", 1, -50, -50, tax_code: "NON")
            ],
            total_tax: 20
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
        expect(sent(body)).to eq(
          expected_body(
            lines: [
              subscription_line,
              qb_line("QB-COUPON", "Coupons", 1, -10, -10),
              qb_line("QB-CREDIT", "Prepaid credit", 1, -30, -30, tax_code: "NON"),
              qb_line("QB-CN", "Credit notes", 1, -15, -15, tax_code: "NON")
            ],
            total_tax: 18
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
        expect(sent(body)["line"]).to eq(
          [
            qb_line("QB-SETUP", "Setup", 2, 25, 50)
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
        expect(sent(body)["line"]).to eq(
          [
            qb_line("QB-CREDIT", "Credits", 10, 1, 10)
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
        expect(body["line"].second["description"]).to eq("API calls • eu")
      end
    end

    context "when the billing entity has its own tax mapping" do
      let(:billing_entity_tax_mapping) do
        create(:integration_item, integration:, item_type: :tax, tax_rate: "0", external_id: "TAX-BE")
        create(:quickbooks_collection_mapping, integration:, billing_entity:, mapping_type: :tax, settings: {external_id: "TAX-BE"})
      end
      let(:mappings) { super() + [billing_entity_tax_mapping] }

      it "uses the billing entity mapping over the organization one" do
        expect(body["txnTaxDetail"]).to eq("txnTaxCodeRef" => {"value" => "TAX-BE"}, "totalTax" => 11)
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
          expect(body["line"].third.dig("salesItemLineDetail", "itemRef")).to eq("value" => "QB-FALLBACK")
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
          expect(body["line"].map { |line| line["description"] }).not_to include("Coupons")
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

      it "sends the number without its dashes and keeps the Lago number in the customer memo" do
        expect(body["docNumber"]).to eq("INV202611000000001")
        expect(body["customerMemo"]).to eq("value" => "Invoice INV-2026-11-000000-001")
      end
    end

    context "with an invoice number of 22 characters without its dashes" do
      let(:number) { "LAGOBILLIN-202611-100001" }

      it "leaves the number out and keeps the Lago number in the customer memo" do
        expect(body).not_to have_key("docNumber")
        expect(body["customerMemo"]).to eq("value" => "Invoice LAGOBILLIN-202611-100001")
      end
    end

    context "with a 21-character invoice number" do
      let(:number) { "INV-2026-11-00000-001" }

      it "sends the number" do
        expect(body["docNumber"]).to eq("INV-2026-11-00000-001")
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
      context "with a three-decimal currency and no tax mapping" do
        let(:currency) { "KWD" }
        let(:tax_mapping) { nil }

        it { expect_failure("unsupported_currency") }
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

  describe "#private_note" do
    it "names the Lago invoice" do
      expect(payload.private_note).to eq("Lago Invoice: #{invoice.id}")
    end
  end

  describe "credit note credits applied from credit memos" do
    let(:fees_amount_cents) { 10_000 }
    let(:progressive_billing_credit_amount_cents) { 0 }
    let(:coupons_amount_cents) { 0 }
    let(:taxes_amount_cents) { 0 }
    let(:credit_notes_amount_cents) { 1_500 }
    let(:prepaid_credit_amount_cents) { 0 }
    let(:fees) { [subscription_fee] }
    let(:integration_customer) { create(:quickbooks_customer, customer:, integration:, created_at: 1.day.ago) }
    let(:credit_note_created_at) { 1.hour.ago }
    let(:credit_note) do
      create(:credit_note, customer:, invoice: create(:invoice, customer:, organization:), organization:, created_at: credit_note_created_at)
    end
    let!(:credit) do
      create(:credit_note_credit, invoice:, credit_note:, amount_cents: 1_500, amount_currency: currency, organization:)
    end

    before { integration.update!(sync_credit_notes: true) }

    context "when the credit note has its credit memo" do
      before { create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note, external_id: "2376") }

      it "sends no credit notes line, expects the total before the credit and applies it from the memo" do
        expect(sent(payload.body)["line"]).to eq([subscription_line])
        expect(payload.credits_to_apply).to eq([[credit, "2376"]])
        expect(payload.credit_memos_pending?).to be(false)
      end

      it "builds a zero-amount payment applying the memo to the invoice" do
        expect(payload.credit_application_body(credit:, invoice_id: "145", credit_memo_id: "2376")).to eq(
          "CustomerRef" => {"value" => integration_customer.external_customer_id},
          "TotalAmt" => 0,
          "TxnDate" => "2026-11-01",
          "PrivateNote" => "Lago Credit Applied: #{credit.id}",
          "Line" => [
            {"Amount" => 15, "LinkedTxn" => [{"TxnId" => "145", "TxnType" => "Invoice"}]},
            {"Amount" => 15, "LinkedTxn" => [{"TxnId" => "2376", "TxnType" => "CreditMemo"}]}
          ]
        )
      end
    end

    context "when the credit memo is not synced yet" do
      it "waits for it" do
        expect(payload.credits_to_apply).to eq([[credit, nil]])
        expect(payload.credit_memos_pending?).to be(true)
      end
    end

    context "when the credit note was created before the customer was linked to QuickBooks" do
      let(:credit_note_created_at) { 2.days.ago }

      it "keeps the credit on the credit notes line, since its sync never ran" do
        expect(sent(payload.body)["line"]).to eq([subscription_line, qb_line("QB-CN", "Credit notes", 1, -15, -15, tax_code: "NON")])
        expect(payload.credits_to_apply).to be_empty
      end

      context "when its credit memo was synced since" do
        before { create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note, external_id: "2376") }

        it "applies it from the memo" do
          expect(payload.credits_to_apply).to eq([[credit, "2376"]])
        end
      end
    end

    context "when the credit note sync stopped retrying without a memo" do
      let(:credit_note_created_at) { (described_class::CREDIT_MEMO_WAIT + 1.minute).ago }

      it "keeps the credit on the credit notes line, since its sync failed for good" do
        expect(sent(payload.body)["line"]).to eq([subscription_line, qb_line("QB-CN", "Credit notes", 1, -15, -15, tax_code: "NON")])
        expect(payload.credits_to_apply).to be_empty
        expect(payload.credit_memos_pending?).to be(false)
      end
    end

    context "when an earlier invoice in QuickBooks used a credit of the credit note on its line" do
      before do
        earlier_invoice = create(:invoice, customer:, organization:)
        create(:credit_note_credit, invoice: earlier_invoice, credit_note:, organization:)
        create(:integration_resource, integration:, syncable: earlier_invoice, resource_type: :invoice)
      end

      it "keeps this credit on the credit notes line too, since the credit note gets no memo" do
        expect(sent(payload.body)["line"]).to eq([subscription_line, qb_line("QB-CN", "Credit notes", 1, -15, -15, tax_code: "NON")])
        expect(payload.credit_memos_pending?).to be(false)
      end
    end

    context "when only another integration has a memo for the credit note" do
      before do
        other = create(:quickbooks_integration, organization: create(:organization))
        create(:integration_resource, integration: other, syncable: credit_note, resource_type: :credit_note, external_id: "999")
      end

      it "does not use it" do
        expect(payload.credit_memos_pending?).to be(true)
      end
    end

    context "when the integration does not sync credit notes" do
      before { integration.update!(sync_credit_notes: false) }

      it "keeps the credit on the credit notes line, since no memo will come" do
        expect(sent(payload.body)["line"]).to eq([subscription_line, qb_line("QB-CN", "Credit notes", 1, -15, -15, tax_code: "NON")])
        expect(payload.credits_to_apply).to be_empty
      end
    end

    context "with credits of several credit notes and of another invoice" do
      let(:later_credit_note) { create(:credit_note, customer:, invoice: create(:invoice, customer:, organization:), organization:) }
      let(:credit_notes_amount_cents) { 2_000 }
      let!(:later_credit) do
        create(:credit_note_credit, invoice:, credit_note: later_credit_note, amount_cents: 500, amount_currency: currency, organization:, created_at: 1.minute.from_now)
      end

      before do
        create(:credit_note_credit, invoice: create(:invoice, customer:, organization:), credit_note:, amount_cents: 100, amount_currency: currency, organization:)
        create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note, external_id: "2376")
        create(:integration_resource, integration:, syncable: later_credit_note, resource_type: :credit_note, external_id: "2377")
      end

      it "applies only this invoice's credits, oldest first" do
        expect(payload.credits_to_apply).to eq([[credit, "2376"], [later_credit, "2377"]])
      end
    end
  end
end
