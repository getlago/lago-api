# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Invoices::GeneratedService do
  subject(:webhook_service) { described_class.new(object: invoice) }

  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:) }
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:organization) { create(:organization) }

  describe ".call" do
    it_behaves_like "creates webhook", "invoice.generated", "invoice", {"fees_amount_cents" => Integer}
    it_behaves_like "sends the catalog invoice on v2"

    context "with the omit_large_invoice_webhook_fees flag and an invoice at the threshold" do
      include WebhookFeesHelper

      before do
        organization.enable_feature_flag!(:omit_large_invoice_webhook_fees)
        insert_fees(invoice, Webhooks::Invoices::LargeInvoiceFees::LARGE_INVOICE_FEES_THRESHOLD)
      end

      it "keeps the payload shape" do
        webhook_service.call

        expected = ::V1::InvoiceSerializer.new(invoice.reload, root_name: "invoice", includes: %i[customer]).for_webhook!.serialize
        expect(last_payload).to eq(JSON.parse(expected.to_json))
        expect(last_payload).not_to have_key("fees")
      end
    end
  end
end
