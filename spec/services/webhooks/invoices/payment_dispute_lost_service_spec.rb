# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Invoices::PaymentDisputeLostService do
  subject(:webhook_service) { described_class.new(object: invoice) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:) }
  let(:invoice) { create(:invoice, :dispute_lost, customer:, organization:) }

  before do
    create_list(:fee, 2, invoice:)
    create_list(:credit, 2, invoice:)
  end

  describe ".call" do
    it_behaves_like "creates webhook", "invoice.payment_dispute_lost", "payment_dispute_lost", {"invoice" => Hash}

    it "keeps the v1 invoice for a legacy invoice" do
      webhook_service.call

      payload = Webhook.order(created_at: :desc).first.payload["payment_dispute_lost"]["invoice"]
      expect(payload).to include("lago_id" => invoice.id)
      expect(payload).to have_key("self_billed")
      expect(payload).not_to have_key("contracts")
    end

    context "with the omit_large_invoice_webhook_fees flag and an invoice at the threshold" do
      include WebhookFeesHelper

      before do
        organization.enable_feature_flag!(:omit_large_invoice_webhook_fees)
        insert_fees(invoice, Webhooks::Invoices::LargeInvoiceFees::LARGE_INVOICE_FEES_THRESHOLD - invoice.fees.count)
      end

      it "keeps the payload shape" do
        webhook_service.call

        expected = ::V1::Invoices::PaymentDisputeLostSerializer.new(invoice.reload, root_name: "payment_dispute_lost").for_webhook!.serialize
        payload = Webhook.order(created_at: :desc).first.payload["payment_dispute_lost"]
        expect(payload).to eq(JSON.parse(expected.to_json))
        expect(payload["invoice"]).to include("lago_id" => invoice.id, "customer" => Hash)
        expect(payload["invoice"]).not_to have_key("fees")
      end
    end

    context "with a catalog invoice" do
      subject(:webhook_service) { described_class.new(object: catalog_invoice, options: {provider_error: {"message" => "declined"}}) }

      let(:catalog_invoice) { create(:invoice, :dispute_lost, organization:, customer:, invoice_type: :contract) }

      it "sends the v2 invoice with the provider error" do
        webhook_service.call

        payload = Webhook.order(created_at: :desc).first.payload["payment_dispute_lost"]
        expect(payload["invoice"]).to include("lago_id" => catalog_invoice.id, "invoice_type" => "contract", "applied_taxes" => [], "contracts" => [], "applied_invoice_custom_sections" => [], "error_details" => [])
        expect(payload["invoice"]).not_to include("fees", "customer")
        expect(payload["invoice"]).not_to have_key("subscriptions")
        expect(payload["invoice"]).not_to have_key("self_billed")
        expect(payload["provider_error"]).to eq("message" => "declined")
      end
    end
  end
end
