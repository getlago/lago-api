# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::PaymentProviders::InvoicePaymentFailureService do
  subject(:webhook_service) { described_class.new(object: invoice, options: webhook_options) }

  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:) }
  let(:organization) { create(:organization) }
  let(:webhook_options) { {provider_error: {message: "message", error_code: "code"}} }

  describe ".call" do
    it_behaves_like "creates webhook", "invoice.payment_failure", "payment_provider_invoice_payment_error"

    context "with the omit_large_invoice_webhook_fees flag and an invoice at the threshold" do
      include WebhookFeesHelper

      before do
        organization.enable_feature_flag!(:omit_large_invoice_webhook_fees)
        insert_fees(invoice, Webhooks::Invoices::LargeInvoiceFees::LARGE_INVOICE_FEES_THRESHOLD)
      end

      it "keeps the payload shape" do
        webhook_service.call

        payload = Webhook.order(created_at: :desc).first.payload["payment_provider_invoice_payment_error"]
        expect(payload).to eq(
          "lago_invoice_id" => invoice.id,
          "lago_customer_id" => customer.id,
          "external_customer_id" => customer.external_id,
          "provider_customer_id" => nil,
          "payment_provider" => customer.payment_provider,
          "payment_provider_code" => customer.payment_provider_code,
          "provider_error" => {"message" => "message", "error_code" => "code"},
          "error_details" => nil
        )
      end
    end
  end
end
