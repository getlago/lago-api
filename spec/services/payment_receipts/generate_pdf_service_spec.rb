# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentReceipts::GeneratePdfService do
  subject(:payment_receipt_generate_service) { described_class.new(payment_receipt:, context:) }

  let(:context) { "graphql" }
  let(:subscription) { create(:subscription, organization:, customer:) }
  let(:invoice) { create(:invoice, customer:, status: :finalized, organization:) }
  let(:payment) { create(:payment, payable: invoice) }
  let(:payment_receipt) { create(:payment_receipt, payment:, organization:) }
  let(:blank_pdf_path) { Rails.root.join("spec/fixtures/blank.pdf") }

  let_it_be(:organization) { create_default(:organization, name: "LAGO") }
  let_it_be(:customer) { create_default(:customer, organization:) }

  before_all do
    create_default(:plan)
  end

  before do
    billing_entity = organization.default_billing_entity
    billing_entity.logo.attach(
      io: File.open(Rails.root.join("spec/factories/images/logo.png")),
      content_type: "image/png",
      filename: "logo"
    )
    stub_pdf_generation
  end

  describe "#call" do
    it "generates the payment receipt synchronously" do
      result = payment_receipt_generate_service.call

      expect(result.payment_receipt.file).to be_present
    end

    it "calls the SendWebhook job" do
      expect { payment_receipt_generate_service.call }.to have_enqueued_job(SendWebhookJob)
    end

    it "produces an activity log" do
      receipt = described_class.call(payment_receipt:, context:).payment_receipt

      expect(Utils::ActivityLog).to have_produced("payment_receipt.generated").with(receipt)
    end

    context "when the PDF generator returns a PDF" do
      before { stub_pdf_generation(pdf: File.binread(blank_pdf_path)) }

      it "attaches the PDF named after the payment receipt number" do
        result = payment_receipt_generate_service.call

        expect(result.payment_receipt.file.filename.to_s).to eq("#{payment_receipt.number}.pdf")
        expect(result.payment_receipt.file.content_type).to eq("application/pdf")
      end
    end

    context "when the worker stops during the storage upload" do
      it_behaves_like "an attachment uploaded before it is attached", :file, webhook: "payment_receipt.generated" do
        let(:record) { payment_receipt }
        let(:generate_document) { -> { described_class.call(payment_receipt:, context:) } }
      end
    end

    context "with not found payment receipt" do
      let(:payment_receipt) { nil }

      it "returns a result with error" do
        result = payment_receipt_generate_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("payment_receipt_not_found")
      end
    end

    context "when related to a progressive billing invoice" do
      let(:invoice) do
        create(:invoice, :progressive_billing_invoice, customer:, status: :finalized, organization:)
      end

      it "successfully generates the payment receipt" do
        result = payment_receipt_generate_service.call

        expect(result.payment_receipt.file).to be_present
      end
    end

    context "when related to a catalog invoice of fees paid in advance" do
      let(:invoice) { create(:invoice, customer:, status: :finalized, organization:, invoice_type: :advance_charges) }
      let(:contract) { create(:contract, organization:, customer:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

      before do
        create(
          :fee,
          invoice:,
          subscription: nil,
          fee_type: :product,
          invoiceable: contract_rate_card.rate_card.product,
          contract:,
          contract_rate_card:,
          rate_card_rate: create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
        )
      end

      it "renders the receipt from the catalog receipt template" do
        result = payment_receipt_generate_service.call

        expect(result.payment_receipt.file.download).to include("invoice-resume-table", I18n.t("invoice.already_paid"))
      end
    end

    context "when related to a credit purchase invoice" do
      subject(:receipt_text) do
        document = Nokogiri::HTML(payment_receipt_generate_service.call.payment_receipt.file.download)
        document.css("style").remove
        document.xpath("//body//text()").map(&:text).join(" ").squish
      end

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

      let(:fee) do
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
      end

      before do
        # 8000 * 20 / 100 = 1600
        create(:fee_applied_tax, fee:, tax_name: "VAT", tax_rate: 20, amount_cents: 1_600)
        create(:invoice_applied_tax, invoice:, tax_name: "VAT", tax_rate: 20, amount_cents: 1_600, fees_amount_cents: 8_000, taxable_base_amount_cents: 8_000)
      end

      it "prints the purchase line, then the totals" do
        expect(receipt_text).to include("Item Units Unit price Tax rate Amount Prepaid credits - API credits 100 €0.80 20.0% €80.00")
        expect(receipt_text).to include("Subtotal (excl. tax) €80.00 VAT (20.0% on €80.00) €16.00")
        expect(receipt_text).to include("Total €96.00")
      end
    end

    context "with already generated file" do
      before do
        payment_receipt.file.attach(
          io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.pdf"))),
          filename: "receipt.pdf",
          content_type: "application/pdf"
        )
      end

      it "does not generate the pdf" do
        allow(LagoHttpClient::Client).to receive(:new)

        payment_receipt_generate_service.call

        expect(LagoHttpClient::Client).not_to have_received(:new)
      end

      it "does not call the SendWebhook job" do
        expect { payment_receipt_generate_service.call }.not_to have_enqueued_job(SendWebhookJob)
      end
    end

    context "when in API context" do
      let(:context) { "api" }

      it "calls the SendWebhook job" do
        expect { payment_receipt_generate_service.call }.to have_enqueued_job(SendWebhookJob)
      end
    end

    context "when in Admin context" do
      let(:context) { "admin" }

      before do
        payment_receipt.file.attach(
          io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.pdf"))),
          filename: "receipt.pdf",
          content_type: "application/pdf"
        )
      end

      it "generates the invoice synchronously" do
        result = payment_receipt_generate_service.call

        expect(result.payment_receipt.file.filename.to_s).not_to eq("receipt.pdf")
      end
    end

    context "when creating temp files" do
      let(:pdf_tempfile) { instance_double(Tempfile).as_null_object }

      before do
        allow(pdf_tempfile).to receive(:path).and_return(blank_pdf_path)
        allow(Tempfile).to receive(:new).and_call_original
        allow(Tempfile).to receive(:new).with([payment_receipt.number, ".pdf"]).and_return(pdf_tempfile)
      end

      it "unlink the pdf file at the end" do
        described_class.call(payment_receipt:, context:)

        expect(pdf_tempfile).to have_received(:unlink)
      end
    end

    context "when einvoicing is enabled" do
      let(:fake_xml) { "<xml>content</xml>" }
      let(:country) { nil }
      let(:create_xml_result) { EInvoices::Payments::Cii::CreateService::Result.new.tap { |result| result.xml = fake_xml } }

      before do
        payment_receipt.billing_entity.update(country:, einvoicing: true)

        allow(EInvoices::Payments::Cii::CreateService).to receive(:call).and_return(create_xml_result)
        allow(Utils::PdfAttachmentService).to receive(:call!)
      end

      context "with FR country" do
        let(:country) { "FR" }

        context "when the organization is a sandbox" do
          let(:sandbox_organization) { create(:organization, :sandbox, production_organization: organization) }
          let(:sandbox_customer) { create(:customer, organization: sandbox_organization) }
          let(:invoice) { create(:invoice, customer: sandbox_customer, status: :finalized, organization: sandbox_organization) }
          let(:payment_receipt) { create(:payment_receipt, payment:, organization: sandbox_organization) }

          it "does not attach the CII XML" do
            result = described_class.call(payment_receipt:, context:)

            expect(EInvoices::Payments::Cii::CreateService).not_to have_received(:call)
            expect(Utils::PdfAttachmentService).not_to have_received(:call!)
            expect(result.payment_receipt.file).to be_present
          end
        end

        it "generates the payment_receipt with attached cii xml synchronously" do
          result = described_class.call(payment_receipt:, context:)

          expect(Utils::PdfAttachmentService).to have_received(:call!).with(
            file: kind_of(Tempfile),
            attachment_content: fake_xml,
            attachment_name: "factur-x.xml"
          )
          expect(EInvoices::Payments::Cii::CreateService).to have_received(:call)
          expect(result.payment_receipt.file).to be_present
        end

        context "when the PDF generator returns a PDF" do
          before { stub_pdf_generation(pdf: File.binread(blank_pdf_path)) }

          it "attaches the PDF named after the payment receipt number" do
            result = described_class.call(payment_receipt:, context:)

            expect(result.payment_receipt.file.filename.to_s).to eq("#{payment_receipt.number}.pdf")
            expect(result.payment_receipt.file.content_type).to eq("application/pdf")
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
            expect { payment_receipt_generate_service.call }.to raise_error(BaseService::ThirdPartyFailure)
          end
        end
      end
    end
  end

  describe "#render_html" do
    subject(:html) { payment_receipt_generate_service.render_html }

    let(:invoice) { create(:invoice, customer: create(:customer, organization:, document_locale: "fr"), status: :finalized, organization:) }
    let(:pdf_generator) { instance_double(Utils::PdfGenerator) }

    before do
      allow(Utils::PdfGenerator).to receive(:new).and_return(pdf_generator)
      allow(pdf_generator).to receive(:render_html) { I18n.locale.to_s }
    end

    it "renders in the customer document locale" do
      expect(html).to eq("fr")
    end
  end
end
