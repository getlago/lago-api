# frozen_string_literal: true

# Expects `webhook_service`, `invoice` (a v1 invoice), `organization` and `customer`.
# `includes_without_fees` lists the v1 includes of the service, fees left out.
# `catalog: false` skips the catalog invoice example, for a service that always renders v1.
RSpec.shared_examples "omits fees of large invoices" do |includes_without_fees, options = {}|
  include WebhookFeesHelper

  let(:threshold) { Webhooks::Invoices::LargeInvoiceFees::LARGE_INVOICE_FEES_THRESHOLD }

  def serialized(serializer)
    JSON.parse(serializer.for_webhook!.serialize.to_json)
  end

  context "with the omit_large_invoice_webhook_fees flag" do
    before { organization.enable_feature_flag!(:omit_large_invoice_webhook_fees) }

    context "when the invoice reaches the threshold" do
      before { insert_fees(invoice, threshold - invoice.fees.count) }

      it "leaves the fees out of the payload and keeps every other field" do
        webhook_service.call

        expected = serialized(::V1::InvoiceSerializer.new(invoice.reload, root_name: "invoice", includes: includes_without_fees))
        expect(invoice.fees.count).to eq(threshold)
        expect(last_payload).not_to have_key("fees")
        expect(last_payload).to eq(expected)
      end
    end

    context "when the invoice is one fee below the threshold" do
      before { insert_fees(invoice, threshold - 1 - invoice.fees.count) }

      it "keeps the fees in the payload" do
        webhook_service.call

        expect(last_payload["fees"].pluck("lago_id")).to match_array(invoice.reload.fees.ids)
        expect(last_payload["fees"].size).to eq(threshold - 1)
      end
    end

    context "when discarded fees bring the invoice to the threshold" do
      before do
        insert_fees(invoice, threshold - invoice.fees.count)
        invoice.fees.limit(1).update_all(deleted_at: Time.current, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      end

      it "ignores discarded fees when counting" do
        webhook_service.call

        expect(Fee.unscoped.where(invoice:).count).to eq(threshold)
        expect(last_payload["fees"].size).to eq(threshold - 1)
      end
    end

    context "when the invoice has no fees" do
      let(:empty_invoice) { create(:invoice, customer:, organization:) }

      it "keeps the empty fees in the payload" do
        described_class.new(object: empty_invoice).call

        expect(last_payload).to include("lago_id" => empty_invoice.id, "fees" => [])
      end
    end

    if options.fetch(:catalog, true)
      context "with a catalog invoice reaching the threshold" do
        let(:catalog_invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }

        before { insert_fees(catalog_invoice, threshold) }

        it "sends the unchanged v2 payload" do
          described_class.new(object: catalog_invoice).call

          expected = serialized(::V2::InvoiceSerializer.new(catalog_invoice.reload, root_name: "invoice"))
          expect(last_payload).to include("lago_id" => catalog_invoice.id, "contracts" => [])
          expect(last_payload).not_to include("fees", "customer")
          expect(last_payload).to eq(expected)
        end
      end
    end
  end

  context "without the omit_large_invoice_webhook_fees flag" do
    before { insert_fees(invoice, threshold - invoice.fees.count) }

    it "keeps the fees of an invoice at the threshold" do
      webhook_service.call

      expect(last_payload["fees"].size).to eq(threshold)
    end
  end
end
