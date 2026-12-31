# frozen_string_literal: true

require "rails_helper"

RSpec.describe V2::InvoiceSerializer do
  subject(:serializer) { described_class.new(invoice, root_name: "invoice", includes:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:product) { create(:product, organization:) }

  let(:includes) { [] }
  let(:invoice) do
    create(
      :invoice,
      organization:,
      customer:,
      invoice_type: :contract,
      number: "LAG-2025-001",
      purchase_order_number: "PO-42",
      fees_amount_cents: 1_000,
      prepaid_credit_before_tax_amount_cents: 100,
      prepaid_credit_after_tax_amount_cents: 200,
      sub_total_excluding_taxes_amount_cents: 900,
      taxes_amount_cents: 180,
      sub_total_including_taxes_amount_cents: 1_080,
      total_amount_cents: 880,
      total_paid_amount_cents: 80
    )
  end
  let(:result) { JSON.parse(serializer.to_json)["invoice"] }

  it "serializes the compact payload" do
    expect(result).to eq(
      "lago_id" => invoice.id,
      "number" => "LAG-2025-001",
      "invoice_type" => "contract",
      "status" => "finalized",
      "payment_status" => "pending",
      "billing_entity_code" => invoice.billing_entity.code,
      "lago_customer_id" => customer.id,
      "external_customer_id" => customer.external_id,
      "currency" => "EUR",
      "issuing_date" => invoice.issuing_date.iso8601,
      "payment_due_date" => invoice.payment_due_date.iso8601,
      "payment_overdue" => false,
      "payment_dispute_lost_at" => nil,
      "purchase_order_number" => "PO-42",
      "fees_amount_cents" => 1_000,
      "sub_total_excluding_taxes_amount_cents" => 900,
      "taxes_amount_cents" => 180,
      "sub_total_including_taxes_amount_cents" => 1_080,
      "credit_notes_amount_cents" => 0,
      "wallet_credits_before_tax_amount_cents" => 100,
      "wallet_credits_after_tax_amount_cents" => 200,
      "total_amount_cents" => 880,
      "total_offsetted_credit_note_amount_cents" => 0,
      "total_paid_amount_cents" => 80,
      "total_due_amount_cents" => 800,
      "pdf_url" => nil,
      "xml_url" => nil,
      "voided_at" => nil,
      "created_at" => invoice.created_at.iso8601,
      "updated_at" => invoice.updated_at.iso8601
    )
  end

  context "when the invoice bills fees in advance" do
    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :advance_charges) }

    it "names the type advance_fees" do
      expect(result["invoice_type"]).to eq("advance_fees")
    end

    context "with webhook: true" do
      subject(:serializer) { described_class.new(invoice, root_name: "invoice", webhook: true) }

      let(:invoice) do
        create(:invoice, organization:, customer:, invoice_type: :advance_charges, number: "LAG-2025-003", fees_amount_cents: 1_000)
      end

      before { create(:product_fee, invoice:) }

      it "leaves its fees out" do
        expect(result).to eq(
          "lago_id" => invoice.id,
          "number" => "LAG-2025-003",
          "invoice_type" => "advance_fees",
          "status" => "finalized",
          "payment_status" => "pending",
          "billing_entity_code" => invoice.billing_entity.code,
          "lago_customer_id" => customer.id,
          "external_customer_id" => customer.external_id,
          "currency" => "EUR",
          "issuing_date" => invoice.issuing_date.iso8601,
          "payment_due_date" => invoice.payment_due_date.iso8601,
          "payment_overdue" => false,
          "payment_dispute_lost_at" => nil,
          "purchase_order_number" => nil,
          "fees_amount_cents" => 1_000,
          "sub_total_excluding_taxes_amount_cents" => 0,
          "taxes_amount_cents" => 0,
          "sub_total_including_taxes_amount_cents" => 0,
          "credit_notes_amount_cents" => 0,
          "total_amount_cents" => 0,
          "total_offsetted_credit_note_amount_cents" => 0,
          "total_paid_amount_cents" => 0,
          "total_due_amount_cents" => 0,
          "pdf_url" => nil,
          "xml_url" => nil,
          "voided_at" => nil,
          "created_at" => invoice.created_at.iso8601,
          "updated_at" => invoice.updated_at.iso8601,
          "applied_taxes" => [],
          "contracts" => [],
          "applied_invoice_custom_sections" => [],
          "error_details" => []
        )
      end
    end
  end

  context "when the invoice is a credit purchase invoice" do
    let(:includes) { %i[fees contracts] }
    let(:invoice) do
      create(
        :invoice,
        :credit_purchase,
        organization:,
        customer:,
        number: "LAG-2025-002",
        fees_amount_cents: 8_000,
        sub_total_excluding_taxes_amount_cents: 8_000,
        taxes_amount_cents: 1_600,
        sub_total_including_taxes_amount_cents: 9_600,
        total_amount_cents: 9_600
      )
    end
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "api_credits") }
    let(:entry) do
      create(
        :catalog_wallet_transaction,
        :pending,
        organization:,
        catalog_wallet: wallet,
        purchase_amount_cents: 8_000,
        credit_amount_cents: 10_000
      )
    end
    let(:fee) do
      create(
        :credit_purchase_fee,
        invoice:,
        wallet_transaction: entry,
        amount_cents: 8_000,
        precise_amount_cents: BigDecimal("8000"),
        amount_currency: "EUR",
        units: 100,
        unit_amount_cents: 80,
        precise_unit_amount: BigDecimal("0.8"),
        taxes_amount_cents: 1_600,
        taxes_precise_amount_cents: BigDecimal("1600")
      )
    end

    let(:invoice_body) do
      {
        "lago_id" => invoice.id,
        "number" => "LAG-2025-002",
        "invoice_type" => "credit_purchase",
        "status" => "finalized",
        "payment_status" => "pending",
        "billing_entity_code" => invoice.billing_entity.code,
        "lago_customer_id" => customer.id,
        "external_customer_id" => customer.external_id,
        "currency" => "EUR",
        "issuing_date" => invoice.issuing_date.iso8601,
        "payment_due_date" => invoice.payment_due_date.iso8601,
        "payment_overdue" => false,
        "payment_dispute_lost_at" => nil,
        "purchase_order_number" => nil,
        "fees_amount_cents" => 8_000,
        "sub_total_excluding_taxes_amount_cents" => 8_000,
        "taxes_amount_cents" => 1_600,
        "sub_total_including_taxes_amount_cents" => 9_600,
        "credit_notes_amount_cents" => 0,
        "total_amount_cents" => 9_600,
        "total_offsetted_credit_note_amount_cents" => 0,
        "total_paid_amount_cents" => 0,
        "total_due_amount_cents" => 9_600,
        "pdf_url" => nil,
        "xml_url" => nil,
        "voided_at" => nil,
        "created_at" => invoice.created_at.iso8601,
        "updated_at" => invoice.updated_at.iso8601
      }
    end
    let(:fee_body) do
      {
        "lago_id" => fee.id,
        "lago_invoice_id" => invoice.id,
        "fee_type" => "credit_purchase",
        "lago_customer_id" => customer.id,
        "external_customer_id" => customer.external_id,
        "lago_contract_id" => contract.id,
        "external_contract_id" => contract.external_id,
        "lago_wallet_id" => wallet.id,
        "wallet_code" => "api_credits",
        "lago_wallet_transaction_id" => entry.id,
        "lago_product_id" => nil,
        "product_code" => nil,
        "lago_product_category_id" => nil,
        "product_category_code" => nil,
        "lago_product_filter_id" => nil,
        "product_filter_code" => nil,
        "lago_rate_card_id" => nil,
        "rate_card_code" => nil,
        "lago_rate_id" => nil,
        "rate_code" => nil,
        "lago_rate_override_id" => nil,
        "lago_true_up_parent_fee_id" => nil,
        "lago_true_up_fee_id" => nil,
        "event_transaction_id" => nil,
        "display_on_invoice" => nil,
        "product_invoice_display_name" => nil,
        "product_category_invoice_display_name" => nil,
        "product_filter_invoice_display_name" => nil,
        "filters" => nil,
        "billing_timing" => "arrears",
        "grouped_by" => {},
        "from_datetime" => nil,
        "to_datetime" => nil,
        "currency" => "EUR",
        "units" => "100.0",
        "total_aggregated_units" => nil,
        "events_count" => nil,
        "unit_amount_cents" => 80,
        "precise_unit_amount_cents" => "80.0",
        "amount_cents" => 8_000,
        "wallet_credits_before_tax_amount_cents" => 0,
        "wallet_credits_after_tax_amount_cents" => 0,
        "sub_total_excluding_taxes_amount_cents" => 8_000,
        "taxes_amount_cents" => 1_600,
        "sub_total_including_taxes_amount_cents" => 8_000 + 1_600,
        "credit_notes_amount_cents" => 0,
        "total_amount_cents" => 9_600,
        "amount_details" => {},
        "pricing_unit_details" => nil,
        "payment_status" => "pending",
        "succeeded_at" => nil,
        "failed_at" => nil,
        "refunded_at" => nil,
        "created_at" => fee.created_at.iso8601,
        "updated_at" => fee.updated_at.iso8601,
        "deleted_at" => nil
      }
    end

    before { fee }

    it "expands its purchase fee, with no contract" do
      expect(result).to eq(invoice_body.merge("fees" => [fee_body], "contracts" => []))
    end

    context "with webhook: true" do
      subject(:serializer) { described_class.new(invoice, root_name: "invoice", webhook: true) }

      let(:tax) { create(:tax, organization:, rate: 20) }
      let(:applied_tax) do
        create(:invoice_applied_tax, invoice:, tax:, amount_cents: 1_600, fees_amount_cents: 8_000)
      end

      before { applied_tax }

      it "embeds its purchase fee before the other webhook expansions" do
        expect(result).to eq(
          invoice_body.merge(
            "fees" => [fee_body],
            "applied_taxes" => [
              {
                "lago_id" => applied_tax.id,
                "lago_invoice_id" => invoice.id,
                "lago_tax_id" => tax.id,
                "tax_name" => "VAT",
                "tax_code" => tax.code,
                "tax_rate" => 20.0,
                "tax_description" => "French Standard VAT",
                "amount_cents" => 1_600, # 8000 * 20 / 100
                "fees_amount_cents" => 8_000,
                "created_at" => applied_tax.created_at.iso8601,
                "updated_at" => applied_tax.updated_at.iso8601
              }
            ],
            "contracts" => [],
            "applied_invoice_custom_sections" => [],
            "error_details" => []
          )
        )
      end
    end
  end

  context "with every expansion" do
    let(:includes) { described_class.expandable_names }
    let(:tax) { create(:tax, organization:) }
    let(:other_contract) { create(:contract, organization:, customer:) }
    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }
    let(:other_contract_rate_card) { create(:contract_rate_card, organization:, contract: other_contract, rate_card:) }
    let(:fee_attributes) do
      {invoice:, subscription: nil, fee_type: :product, invoiceable: product, contract:, contract_rate_card:, rate_card_rate:}
    end
    let(:later_fee) { create(:fee, fee_attributes.merge(created_at: 1.hour.ago)) }
    let(:earlier_fee) { create(:fee, fee_attributes.merge(created_at: 2.hours.ago)) }
    let(:event_fee) do
      create(
        :fee,
        fee_attributes.merge(
          contract: other_contract,
          contract_rate_card: other_contract_rate_card,
          pay_in_advance: true,
          pay_in_advance_event_transaction_id: "tx_1"
        )
      )
    end
    let(:applied_tax) { create(:invoice_applied_tax, invoice:, tax:, fees_amount_cents: 900) }
    let(:custom_section) { create(:applied_invoice_custom_section, invoice:) }
    let(:error_detail) { create(:error_detail, owner: invoice, error_code: "tax_error", details: {"code" => "x"}) }

    before do
      later_fee
      earlier_fee
      event_fee
      applied_tax
      custom_section
      error_detail
    end

    it "adds the expansions after the invoice, in their declared order" do
      expect(result.keys.last(7)).to eq(%w[fees applied_taxes customer contracts applied_invoice_custom_sections error_details applied_wallet_credits])
      expect(result["customer"]).to eq(JSON.parse(V2::CustomerSerializer.new(customer).serialize.to_json))
      expect(result["applied_wallet_credits"]).to eq([])
    end

    it "serializes the fees in creation order with the flat v2 fee shape" do
      expect(result["fees"].map { it["lago_id"] }).to eq([earlier_fee.id, later_fee.id, event_fee.id])
      expect(result["fees"].first).to include(
        "lago_invoice_id" => invoice.id,
        "lago_contract_id" => contract.id,
        "lago_product_id" => product.id,
        "product_code" => product.code
      )
      expect(result["fees"].first).not_to have_key("lago_subscription_id")
      expect(result["fees"].first).not_to have_key("applied_taxes")
      expect(result["fees"].flat_map(&:keys)).not_to include("total_after_credits_amount_cents")
    end

    context "with the contracts only" do
      let(:includes) { %i[contracts] }
      let(:contract) { create(:contract, organization:, customer:, catalog_plan: create(:catalog_plan, organization:)) }
      let(:other_contract) { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan: create(:catalog_plan, organization:)) }

      it "loads the customers, billing entities and plans of all the contracts at once" do
        tables = []
        callback = ->(*, payload) { tables << payload[:sql][/FROM "(customers|billing_entities|#{CatalogPlan.table_name})"/, 1] }

        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { result }

        expect(result["contracts"].size).to eq(2)
        expect(tables.compact.tally).to eq("customers" => 1, "billing_entities" => 1, CatalogPlan.table_name => 1)
      end
    end

    context "with the fees of a deleted product" do
      let(:includes) { %i[fees] }

      before { Product.find(product.id).discard! }

      it "loads the product and its category once for all the fees" do
        tables = []
        callback = ->(*, payload) { tables << payload[:sql][/FROM "(products|product_categories)"/, 1] }

        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { result }

        expect(result["fees"].map { it["product_code"] }).to eq([product.code] * 3)
        expect(tables.compact.tally).to eq("products" => 1, "product_categories" => 1)
      end
    end

    it "lists the distinct contracts the fees were billed from" do
      expect(invoice.contracts).to match_array([contract, other_contract])
      expect(result["contracts"]).to eq(
        [contract, other_contract].map { JSON.parse(V2::ContractSerializer.new(it).serialize.to_json) }
      )
    end

    it "serializes the tax lines without a currency" do
      expect(result["applied_taxes"]).to eq(
        [
          {
            "lago_id" => applied_tax.id,
            "lago_invoice_id" => invoice.id,
            "lago_tax_id" => tax.id,
            "tax_name" => "VAT",
            "tax_code" => tax.code,
            "tax_rate" => 20.0,
            "tax_description" => "French Standard VAT",
            "amount_cents" => 200,
            "fees_amount_cents" => 900,
            "created_at" => applied_tax.created_at.iso8601,
            "updated_at" => applied_tax.updated_at.iso8601
          }
        ]
      )
    end

    context "when the invoice also holds a legacy fee" do
      let(:includes) { %i[fees] }

      before { create(:fee, invoice:) }

      it "expands its product fees only" do
        expect(result["fees"].map { it["lago_id"] }).to eq([earlier_fee.id, later_fee.id, event_fee.id])
      end
    end

    context "with several applied taxes, custom sections and error details" do
      let(:earlier_tax) { create(:invoice_applied_tax, invoice:, tax: create(:tax, organization:), created_at: 1.day.ago) }
      let(:earlier_section) { create(:applied_invoice_custom_section, invoice:, created_at: 1.day.ago) }
      let(:earlier_error) { create(:error_detail, owner: invoice, error_code: "tax_voiding_error", created_at: 1.day.ago) }

      before do
        earlier_tax
        earlier_section
        earlier_error
      end

      it "lists each collection in creation order" do
        expect(result["applied_taxes"].map { it["lago_id"] }).to eq([earlier_tax.id, applied_tax.id])
        expect(result["applied_invoice_custom_sections"].map { it["lago_id"] }).to eq([earlier_section.id, custom_section.id])
        expect(result["error_details"].map { it["lago_id"] }).to eq([earlier_error.id, error_detail.id])
      end
    end

    it "serializes the custom sections and error details" do
      expect(result["applied_invoice_custom_sections"]).to eq(
        [
          {
            "lago_id" => custom_section.id,
            "lago_invoice_id" => invoice.id,
            "code" => custom_section.code,
            "details" => custom_section.details,
            "display_name" => custom_section.display_name,
            "created_at" => custom_section.created_at.iso8601,
            "updated_at" => custom_section.updated_at.iso8601
          }
        ]
      )
      expect(result["error_details"]).to eq(
        [
          {
            "lago_id" => error_detail.id,
            "error_code" => "tax_error",
            "details" => {"code" => "x"},
            "created_at" => error_detail.created_at.iso8601,
            "updated_at" => error_detail.updated_at.iso8601,
            "deleted_at" => nil
          }
        ]
      )
    end

    context "with webhook: true" do
      subject(:serializer) { described_class.new(invoice, root_name: "invoice", webhook: true) }

      it "leaves the fees, customer and applied wallet credits out" do
        expect(result.keys.last(4)).to eq(%w[applied_taxes contracts applied_invoice_custom_sections error_details])
        expect(result).not_to include("fees", "customer", "applied_wallet_credits")
      end
    end
  end
end
