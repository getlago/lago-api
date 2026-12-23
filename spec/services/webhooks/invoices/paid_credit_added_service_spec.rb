# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Invoices::PaidCreditAddedService do
  subject(:webhook_service) { described_class.new(object: invoice) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:) }

  describe ".call" do
    it_behaves_like "creates webhook", "invoice.paid_credit_added", "invoice"
    it_behaves_like "omits fees of large invoices", %i[customer applied_taxes applied_invoice_custom_sections]
    it_behaves_like "sends the catalog invoice on v2"

    context "with a credit purchase invoice" do
      subject(:webhook_service) { described_class.new(object: purchase_invoice) }

      let(:contract) { create(:contract, organization:, customer:) }
      let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "api_credits") }
      let(:entry) do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000, credit_amount_cents: 10_000)
      end
      let(:purchase_invoice) do
        create(
          :invoice,
          :credit_purchase,
          organization:,
          customer:,
          number: "LAG-2025-002",
          payment_status: :succeeded,
          fees_amount_cents: 8_000,
          sub_total_excluding_taxes_amount_cents: 8_000,
          sub_total_including_taxes_amount_cents: 8_000,
          total_amount_cents: 8_000,
          total_paid_amount_cents: 8_000
        )
      end
      let(:fee) do
        create(
          :credit_purchase_fee,
          invoice: purchase_invoice,
          wallet_transaction: entry,
          payment_status: :succeeded,
          amount_cents: 8_000,
          precise_amount_cents: BigDecimal("8000"),
          amount_currency: "EUR",
          units: 100,
          unit_amount_cents: 80,
          precise_unit_amount: BigDecimal("0.8")
        )
      end

      before { fee }

      it "sends the v2 payload with its purchase fee" do
        webhook_service.call

        expect(Webhook.order(created_at: :desc).first.payload).to eq(
          "webhook_type" => "invoice.paid_credit_added",
          "object_type" => "invoice",
          "organization_id" => organization.id,
          "invoice" => {
            "lago_id" => purchase_invoice.id,
            "number" => "LAG-2025-002",
            "invoice_type" => "credit_purchase",
            "status" => "finalized",
            "payment_status" => "succeeded",
            "billing_entity_code" => purchase_invoice.billing_entity.code,
            "lago_customer_id" => customer.id,
            "external_customer_id" => customer.external_id,
            "currency" => "EUR",
            "issuing_date" => purchase_invoice.issuing_date.iso8601,
            "payment_due_date" => purchase_invoice.payment_due_date.iso8601,
            "payment_overdue" => false,
            "payment_dispute_lost_at" => nil,
            "purchase_order_number" => nil,
            "fees_amount_cents" => 8_000,
            "sub_total_excluding_taxes_amount_cents" => 8_000,
            "taxes_amount_cents" => 0,
            "sub_total_including_taxes_amount_cents" => 8_000,
            "credit_notes_amount_cents" => 0,
            "total_amount_cents" => 8_000,
            "total_offsetted_credit_note_amount_cents" => 0,
            "total_paid_amount_cents" => 8_000,
            "total_due_amount_cents" => 0,
            "pdf_url" => nil,
            "xml_url" => nil,
            "voided_at" => nil,
            "created_at" => purchase_invoice.created_at.iso8601,
            "updated_at" => purchase_invoice.updated_at.iso8601,
            "fees" => [
              {
                "lago_id" => fee.id,
                "lago_invoice_id" => purchase_invoice.id,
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
                "taxes_amount_cents" => 0,
                "sub_total_including_taxes_amount_cents" => 8_000,
                "credit_notes_amount_cents" => 0,
                "total_amount_cents" => 8_000,
                "amount_details" => {},
                "pricing_unit_details" => nil,
                "payment_status" => "succeeded",
                "succeeded_at" => nil,
                "failed_at" => nil,
                "refunded_at" => nil,
                "created_at" => fee.created_at.iso8601,
                "updated_at" => fee.updated_at.iso8601,
                "deleted_at" => nil
              }
            ],
            "applied_taxes" => [],
            "contracts" => [],
            "applied_invoice_custom_sections" => [],
            "error_details" => []
          }
        )
      end
    end

    context "with a v1 credit invoice" do
      subject(:webhook_service) { described_class.new(object: credit_invoice) }

      let(:wallet_transaction) { create(:wallet_transaction, organization:) }
      let(:credit_invoice) do
        create(
          :invoice,
          :credit,
          organization:,
          customer:,
          number: "LAG-2025-003",
          payment_status: :succeeded,
          fees_amount_cents: 1_000,
          sub_total_excluding_taxes_amount_cents: 1_000,
          sub_total_including_taxes_amount_cents: 1_000,
          total_amount_cents: 1_000,
          total_paid_amount_cents: 1_000
        )
      end
      let(:fee) do
        create(
          :credit_fee,
          invoice: credit_invoice,
          wallet_transaction:,
          payment_status: :succeeded,
          amount_cents: 1_000,
          amount_currency: "EUR",
          units: 10
        )
      end

      before { fee }

      it "keeps the v1 payload with its customer and fees" do
        webhook_service.call

        expect(Webhook.order(created_at: :desc).first.payload).to eq(
          "webhook_type" => "invoice.paid_credit_added",
          "object_type" => "invoice",
          "organization_id" => organization.id,
          "invoice" => {
            "lago_id" => credit_invoice.id,
            "billing_entity_code" => credit_invoice.billing_entity.code,
            "sequential_id" => credit_invoice.sequential_id,
            "number" => "LAG-2025-003",
            "purchase_order_number" => nil,
            "issuing_date" => credit_invoice.issuing_date.iso8601,
            "payment_due_date" => credit_invoice.payment_due_date.iso8601,
            "net_payment_term" => 0,
            "payment_term" => {"term_type" => "net", "days" => 0},
            "invoice_type" => "credit",
            "status" => "finalized",
            "payment_status" => "succeeded",
            "payment_dispute_lost_at" => nil,
            "payment_overdue" => false,
            "currency" => "EUR",
            "fees_amount_cents" => 1_000,
            "taxes_amount_cents" => 0,
            "progressive_billing_credit_amount_cents" => 0,
            "progressive_billing_trigger" => nil,
            "coupons_amount_cents" => 0,
            "credit_notes_amount_cents" => 0,
            "sub_total_excluding_taxes_amount_cents" => 1_000,
            "sub_total_including_taxes_amount_cents" => 1_000,
            "total_amount_cents" => 1_000,
            "total_due_amount_cents" => 0,
            "total_paid_amount_cents" => 1_000,
            "total_offsetted_credit_note_amount_cents" => 0,
            "prepaid_credit_amount_cents" => 0,
            "prepaid_granted_credit_amount_cents" => nil,
            "prepaid_purchased_credit_amount_cents" => nil,
            "file_url" => nil,
            "file_url_expires_at" => nil,
            "xml_url" => nil,
            "xml_url_expires_at" => nil,
            "web_url" => credit_invoice.web_url,
            "version_number" => credit_invoice.version_number,
            "self_billed" => false,
            "created_at" => credit_invoice.created_at.iso8601,
            "updated_at" => credit_invoice.updated_at.iso8601,
            "voided_at" => nil,
            "customer" => JSON.parse(V1::CustomerSerializer.new(customer).serialize.to_json),
            "fees" => [JSON.parse(V1::FeeSerializer.new(fee).serialize.to_json)],
            "applied_taxes" => [],
            "applied_invoice_custom_sections" => []
          }
        )
      end
    end
  end
end
