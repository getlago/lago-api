# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::GeneratePdfService do
  subject(:generate_pdf) { described_class.call(invoice:, context:) }

  let(:context) { "graphql" }
  let(:organization) { create(:organization, name: "LAGO") }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:) }
  let(:invoice) { create(:invoice, customer:, status: :finalized, organization:) }
  let(:credit) { create(:credit, invoice:) }
  let(:fees) { create_list(:fee, 3, invoice:) }
  let(:invoice_subscription) { create(:invoice_subscription, :boundaries, invoice:, subscription:) }
  let(:blank_pdf_path) { Rails.root.join("spec/fixtures/blank.pdf") }

  before do
    invoice_subscription
    stub_pdf_generation
  end

  describe "#call" do
    it "generates the invoice synchronously" do
      result = described_class.call(invoice:, context:)

      expect(result.invoice.file).to be_present
      expect(result.invoice.file.filename.to_s).to eq("#{invoice.number}.pdf")
      expect(ActiveStorage::Blob.service.exist?(result.invoice.file.key)).to be(true)
    end

    it "calls the SendWebhook job" do
      expect { described_class.call(invoice:, context:) }.to have_enqueued_job(SendWebhookJob)
    end

    it "produces an activity log" do
      result = described_class.call(invoice:, context:)

      expect(Utils::ActivityLog).to have_produced("invoice.generated").with(result.invoice)
    end

    context "with not found invoice" do
      let(:invoice_subscription) { nil }
      let(:invoice) { nil }

      it "returns a result with error" do
        result = described_class.call(invoice:, context:)

        expect(result).to be_failure
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "when invoice is draft" do
      let(:invoice) { create(:invoice, customer:, status: :draft, organization:) }

      it "returns a result with error" do
        result = described_class.call(invoice:, context:)

        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("is_draft")
      end
    end

    context "with already generated file" do
      before do
        invoice.file.attach(
          io: StringIO.new(File.read(blank_pdf_path)),
          filename: "invoice.pdf",
          content_type: "application/pdf"
        )
      end

      it "does not generate the pdf" do
        allow(LagoHttpClient::Client).to receive(:new)

        described_class.call(invoice:, context:)

        expect(LagoHttpClient::Client).not_to have_received(:new)
      end
    end

    context "when a billable metric is deleted" do
      let(:billable_metric) { create(:billable_metric, :deleted) }
      let(:fees) { [create(:charge_fee, subscription:, invoice:, charge_filter:, charge:, amount_cents: 10)] }
      let(:charge) { create(:standard_charge, :deleted, billable_metric:) }
      let(:billable_metric_filter) { create(:billable_metric_filter, :deleted, billable_metric:) }
      let(:charge_filter) do
        create(:charge_filter, :deleted, charge_id: charge.id, properties: {amount: "10"})
      end
      let(:charge_filter_value) do
        create(
          :charge_filter_value,
          :deleted,
          charge_filter:,
          billable_metric_filter:,
          values: [billable_metric_filter.values.first]
        )
      end

      before do
        charge_filter_value
      end

      it "generates the invoice synchronously" do
        result = described_class.call(invoice:, context:)

        expect(result.invoice.file).to be_present
      end
    end

    context "when invoice is self billed" do
      let(:invoice) do
        create(:invoice, :self_billed, customer:, status: :finalized, organization:)
      end

      let(:pdf_generator) { instance_double(Utils::PdfGenerator, call_with_middlewares: pdf_response) }

      let(:pdf_response) do
        Utils::PdfGenerator::Result.new.tap { |r| r.io = StringIO.new(pdf_content) }
      end

      let(:pdf_content) { File.read(blank_pdf_path) }

      before do
        allow(Utils::PdfGenerator).to receive(:new).and_return(pdf_generator)
      end

      it "calls the self billed template" do
        described_class.call(invoice:, context:)

        expect(Utils::PdfGenerator).to have_received(:new).with(template: "invoices/v4/self_billed", context: invoice)
      end
    end

    context "when invoice comes from the product catalog" do
      let(:invoice) do
        create(:invoice, :self_billed, invoice_type: :contract, customer:, status: :finalized, organization:)
      end

      let(:pdf_generator) { instance_double(Utils::PdfGenerator, call_with_middlewares: pdf_response) }

      let(:pdf_response) do
        Utils::PdfGenerator::Result.new.tap { |r| r.io = StringIO.new(File.read(blank_pdf_path)) }
      end

      before do
        allow(Utils::PdfGenerator).to receive(:new).and_return(pdf_generator)
      end

      it "calls the product catalog template and footer, even when self billed" do
        described_class.call(invoice:, context:)

        expect(Utils::PdfGenerator).to have_received(:new).with(
          template: "invoices/product_catalog/contract",
          context: invoice,
          footer: "invoices/product_catalog/footer",
          margin_bottom: "1.0167"
        )
      end
    end

    context "when the PDF renderer returns a PDF" do
      before { stub_pdf_generation(pdf: File.binread(blank_pdf_path)) }

      it "attaches it as an application/pdf file named after the invoice number" do
        result = described_class.call(invoice:, context:)

        expect(result.invoice.file.filename.to_s).to eq("#{invoice.number}.pdf")
        expect(result.invoice.file.content_type).to eq("application/pdf")
        expect(ActiveStorage::Blob.service.download(result.invoice.file.key)).to eq(File.binread(blank_pdf_path))
      end
    end

    context "when the worker stops during the storage upload" do
      it_behaves_like "an attachment uploaded before it is attached", :file, webhook: "invoice.generated" do
        let(:record) { invoice }
        let(:generate_document) { -> { described_class.call(invoice:, context:) } }
      end
    end

    context "when in API context" do
      let(:context) { "api" }

      it "calls the SendWebhook job" do
        expect { described_class.call(invoice:, context:) }.to have_enqueued_job(SendWebhookJob)
      end
    end

    context "when in Admin context" do
      let(:context) { "admin" }

      before do
        invoice.file.attach(
          io: StringIO.new(File.read(blank_pdf_path)),
          filename: "invoice.pdf",
          content_type: "application/pdf"
        )
      end

      it "generates the invoice synchronously" do
        result = described_class.call(invoice:, context:)

        expect(result.invoice.file.filename.to_s).to eq("#{invoice.number}.pdf")
        expect(invoice.reload.file.filename.to_s).to eq("#{invoice.number}.pdf")
      end
    end

    context "when notify is false" do
      subject(:generate_pdf) { described_class.call(invoice:, context: "admin", notify: false) }

      before do
        invoice.file.attach(
          io: StringIO.new(File.read(blank_pdf_path)),
          filename: "invoice.pdf",
          content_type: "application/pdf"
        )
      end

      it "regenerates the pdf without the webhook and the activity log" do
        expect { generate_pdf }.not_to have_enqueued_job(SendWebhookJob)

        expect(generate_pdf).to be_success
        expect(invoice.reload.file.filename.to_s).to eq("#{invoice.number}.pdf")
        expect(Utils::ActivityLog).not_to have_produced("invoice.generated")
      end
    end

    context "when creating temp files" do
      let(:pdf_tempfile) { instance_double(Tempfile).as_null_object }

      before do
        allow(pdf_tempfile).to receive(:path).and_return(blank_pdf_path)
        allow(Tempfile).to receive(:new).and_call_original
        allow(Tempfile).to receive(:new).with([invoice.number, ".pdf"]).and_return(pdf_tempfile)
      end

      it "unlink the pdf file at the end" do
        described_class.call(invoice:, context:)

        expect(pdf_tempfile).to have_received(:unlink)
      end
    end

    context "when einvoicing is enabled" do
      let(:fake_xml) { "<xml>content</xml>" }
      let(:country) { nil }
      let(:create_xml_result) { EInvoices::Invoices::Cii::CreateService::Result.new.tap { |result| result.xml = fake_xml } }

      before do
        invoice.billing_entity.update(country:, einvoicing: true)

        allow(EInvoices::Invoices::Cii::CreateService).to receive(:call).and_return(create_xml_result)
        allow(Utils::PdfAttachmentService).to receive(:call!)
      end

      context "with FR country" do
        let(:country) { "FR" }

        context "when the organization is a sandbox" do
          let(:organization) { create(:organization, :sandbox, name: "LAGO") }

          it "does not attach the CII XML" do
            result = described_class.call(invoice:, context:)

            expect(EInvoices::Invoices::Cii::CreateService).not_to have_received(:call)
            expect(Utils::PdfAttachmentService).not_to have_received(:call!)
            expect(result.invoice.file).to be_present
          end
        end

        it "generates the invoice with attached cii xml synchronously" do
          result = described_class.call(invoice:, context:)

          expect(Utils::PdfAttachmentService).to have_received(:call!).with(
            file: kind_of(Tempfile),
            attachment_content: fake_xml,
            attachment_name: "factur-x.xml"
          )
          expect(EInvoices::Invoices::Cii::CreateService).to have_received(:call)
          expect(result.invoice.file.filename.to_s).to eq("#{invoice.number}.pdf")
        end

        context "when the invoice is a contract invoice" do
          let(:invoice) { create(:invoice, customer:, status: :finalized, organization:, invoice_type: :contract) }

          it "does not attach the CII XML" do
            result = described_class.call(invoice:, context:)

            expect(EInvoices::Invoices::Cii::CreateService).not_to have_received(:call)
            expect(Utils::PdfAttachmentService).not_to have_received(:call!)
            expect(result.invoice.file).to be_present
          end
        end

        context "when attaching the CII XML fails" do
          let(:attachment_error) do
            BaseService::ThirdPartyFailure.new(
              Utils::PdfAttachmentService::Result.new,
              third_party: "pdfcpu",
              error_code: "failed",
              error_message: ""
            )
          end

          before do
            allow(Utils::PdfAttachmentService).to receive(:call!).and_raise(attachment_error)
          end

          it "fails PDF generation" do
            expect { generate_pdf }.to raise_error(BaseService::ThirdPartyFailure)
          end
        end
      end
    end
  end

  describe "#render_html" do
    subject(:html) { described_class.new(invoice:).render_html }

    let(:customer) { create(:customer, organization:, document_locale: "fr") }
    let(:pdf_generator) { instance_double(Utils::PdfGenerator) }

    before do
      allow(Utils::PdfGenerator).to receive(:new).and_return(pdf_generator)
      allow(pdf_generator).to receive(:render_html) { I18n.locale.to_s }
    end

    it "renders in the customer document locale" do
      expect(html).to eq("fr")
    end

    context "when the invoice is a credit purchase" do
      subject(:rendered_text) do
        document = Nokogiri::HTML(described_class.new(invoice:).render_html)
        document.css("style").remove
        document.xpath("//body//text()").map(&:text).join(" ").squish
      end

      let(:customer) { create(:customer, organization:, document_locale: "en") }
      let(:wallet) { create(:catalog_wallet, organization:, customer:, name: "Main credits", invoice_display_name: "API credits") }
      let(:entry) do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000, credit_amount_cents: 10_000)
      end
      let(:invoice) do
        create(
          :invoice,
          :credit_purchase,
          organization:,
          customer:,
          status: :finalized,
          currency: "EUR",
          fees_amount_cents: 8_000,
          sub_total_excluding_taxes_amount_cents: 8_000,
          taxes_amount_cents: 1_600,
          sub_total_including_taxes_amount_cents: 9_600,
          total_amount_cents: 9_600
        )
      end

      before do
        allow(Utils::PdfGenerator).to receive(:new).and_call_original
        create(
          :credit_purchase_fee,
          organization:,
          invoice:,
          wallet_transaction: entry,
          invoice_display_name: nil,
          amount_cents: 8_000,
          precise_amount_cents: 8_000,
          amount_currency: "EUR",
          units: 100,
          precise_unit_amount: 0.8,
          unit_amount_cents: 80
        )
        # 8000 * 20 / 100 = 1600
        create(:invoice_applied_tax, invoice:, tax_name: "VAT", tax_rate: 20, amount_cents: 1_600, fees_amount_cents: 8_000, taxable_base_amount_cents: 8_000)
      end

      it "titles the advance invoice and prints the purchase line with its totals" do
        expect(rendered_text).to include("Advance invoice")
        expect(rendered_text).to include("Prepaid credits - API credits 100 €0.80 €80.00")
        expect(rendered_text).to include("Subtotal (excl. tax) €80.00 VAT (20.0% on €80.00) €16.00")
        expect(rendered_text).to include("Total €96.00")
        expect(rendered_text).not_to include(I18n.t("invoice.details_title", locale: :en))
      end
    end
  end
end
