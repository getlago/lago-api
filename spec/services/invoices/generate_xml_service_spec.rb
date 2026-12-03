# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::GenerateXmlService do
  let(:context) { "graphql" }
  let(:organization) { create(:organization, name: "LAGO") }
  let(:billing_entity) { create(:billing_entity, organization:, country: "FR", einvoicing:) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, customer:, billing_entity:, organization:, status:) }
  let(:status) { :finalized }
  let(:einvoicing) { true }
  let(:blank_xml_path) { Rails.root.join("spec/fixtures/blank.xml") }
  let(:fake_xml) { "<xml>content</xml>" }
  let(:create_xml_result) { EInvoices::Invoices::Ubl::CreateService::Result.new.tap { |result| result.xml = fake_xml } }
  let(:xml_service) { EInvoices::Invoices::Ubl::CreateService }

  before do
    invoice
  end

  shared_examples "dont generate" do |section|
    it "does not generate the xml" do
      described_class.call(invoice:, context:)

      expect(xml_service).not_to have_received(:call)
    end
  end

  describe "#call" do
    before do
      allow(xml_service).to receive(:call)
        .with(invoice:)
        .and_return(create_xml_result)
    end

    it "generates the xml synchronously" do
      result = described_class.call(invoice:, context:)

      expect(result.invoice.xml_file).to be_present
      expect(result.invoice.xml_file.filename.to_s).to eq("#{invoice.number}.xml")
      expect(result.invoice.xml_file.content_type).to eq("application/xml")
      expect(result.invoice.xml_file.download).to eq(fake_xml)
    end

    context "when the worker stops during the storage upload" do
      it_behaves_like "an attachment uploaded before it is attached", :xml_file do
        let(:record) { invoice }
        let(:generate_document) { -> { described_class.call(invoice:, context:) } }
      end
    end

    context "when using temp files" do
      let(:xml_tempfile) { instance_double(Tempfile).as_null_object }

      before do
        allow(Tempfile).to receive(:new).with([invoice.number, ".xml"]).and_return(xml_tempfile)
        allow(xml_tempfile).to receive(:path).and_return(blank_xml_path)
      end

      it "removes the temp file at the end" do
        described_class.call(invoice:, context:)

        expect(xml_tempfile).to have_received(:unlink)
      end

      context "when error happens" do
        before do
          allow(invoice).to receive(:save).and_raise(ActiveRecord::RecordInvalid.new)
        end

        it "always removes the temp file" do
          expect {
            described_class.call(invoice:, context:)
          }.to raise_error(ActiveRecord::RecordInvalid)

          expect(xml_tempfile).to have_received(:unlink)
        end
      end
    end

    context "when the organization is a sandbox" do
      let(:organization) { create(:organization, :sandbox, name: "LAGO") }
      # Saved before sandboxes refused e-invoicing, so the XML must still be skipped
      let(:billing_entity) do
        build(:billing_entity, organization:, country: "FR", einvoicing:).tap { it.save!(validate: false) }
      end

      it "does not generate the xml" do
        result = described_class.call(invoice:, context:)

        expect(result).to be_success
        expect(result.invoice.xml_file).not_to be_attached
      end

      it_behaves_like "dont generate"

      context "with admin context" do
        let(:context) { "admin" }

        it "does not generate the xml" do
          result = described_class.call(invoice:, context:)

          expect(result).to be_success
          expect(result.invoice.xml_file).not_to be_attached
        end

        it_behaves_like "dont generate"
      end
    end

    context "when cant generate" do
      context "with invoice not found" do
        let(:invoice) { nil }

        it "results in error" do
          result = described_class.call(invoice:, context:)

          expect(result).not_to be_success
          expect(result.error.error_code).to eq("invoice_not_found")
        end
      end

      context "with invoice as draft" do
        let(:status) { :draft }

        it "results in error" do
          result = described_class.call(invoice:, context:)

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("is_draft")
        end
      end

      context "with already generated a file" do
        before do
          invoice.xml_file.attach(
            io: StringIO.new(File.read(blank_xml_path)),
            filename: "invoice.xml",
            content_type: "application/xml"
          )
        end

        it_behaves_like "dont generate"
      end

      context "when country is not allowed" do
        before do
          billing_entity.country = "BR"
          billing_entity.save!(validate: false)
        end

        it_behaves_like "dont generate"
      end

      context "when einvoicing is disabled" do
        let(:einvoicing) { false }

        it_behaves_like "dont generate"
      end

      context "when the invoice is a contract invoice" do
        let(:invoice) { create(:invoice, customer:, billing_entity:, organization:, status:, invoice_type: :contract) }

        it_behaves_like "dont generate"
      end
    end
  end
end
