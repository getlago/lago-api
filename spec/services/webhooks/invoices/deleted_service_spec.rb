# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Invoices::DeletedService do
  include WebhookFeesHelper

  subject(:webhook_service) { described_class.new(object: invoice) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:) }

  before do
    create_list(:fee, 2, invoice:)
    create_list(:credit, 2, invoice:)
  end

  describe ".call" do
    let(:threshold) { Webhooks::Invoices::ProductCatalogPayload::LARGE_INVOICE_FEES_THRESHOLD }

    it_behaves_like "creates webhook", "invoice.deleted", "invoice", {"fees" => Array, "credits" => Array}
    it_behaves_like "sends the catalog invoice on v2"

    context "with the omit_large_invoice_webhook_fees flag and an invoice at the threshold" do
      before do
        organization.enable_feature_flag!(:omit_large_invoice_webhook_fees)
        insert_fees(invoice, threshold - invoice.fees.count)
      end

      it "keeps the fees in the payload" do
        webhook_service.call

        expect(last_payload["fees"].size).to eq(threshold)
      end
    end
  end
end
