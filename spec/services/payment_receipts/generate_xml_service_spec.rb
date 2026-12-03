# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentReceipts::GenerateXmlService do
  let(:context) { "graphql" }
  let(:invoice) { create(:invoice, total_amount_cents: 1000, number: "INV-24680-OIC-E") }
  let(:payment) do
    create(:payment,
      customer:,
      payment_type: "manual",
      payable: invoice,
      currency: "BRL",
      amount_cents: 1000,
      reference: "its a payment",
      provider_payment_method_data: {last4: "4321"})
  end
  let(:payment_receipt) { create(:payment_receipt, payment:, organization:, billing_entity:) }
  let(:status) { :finalized }
  let(:blank_xml_path) { Rails.root.join("spec/fixtures/blank.xml") }
  let(:fake_xml) { "<xml>content</xml>" }
  let(:create_xml_result) { EInvoices::Payments::Ubl::CreateService::Result.new.tap { |result| result.xml = fake_xml } }
  let(:xml_service) { EInvoices::Payments::Ubl::CreateService }

  let_it_be(:organization, refind: true) { create_default(:organization, name: "LAGO") }
  let_it_be(:einvoicing) { true }
  let_it_be(:billing_entity, refind: true) { create(:billing_entity, organization:, country: "FR", einvoicing:) }
  let_it_be(:customer) { create_default(:customer, organization:) }

  before do
    payment
  end

  shared_examples "dont generate" do |section|
    it "does not generate the xml" do
      described_class.call(payment_receipt:, context:)

      expect(xml_service).not_to have_received(:call)
    end
  end

  describe "#call" do
    before do
      allow(xml_service).to receive(:call)
        .with(payment:)
        .and_return(create_xml_result)
    end

    it "generates the xml synchronously" do
      result = described_class.call(payment_receipt:, context:)

      expect(result.payment_receipt.xml_file).to be_present
      expect(result.payment_receipt.xml_file.filename.to_s).to eq("#{payment_receipt.number}.xml")
      expect(result.payment_receipt.xml_file.content_type).to eq("application/xml")
      expect(result.payment_receipt.xml_file.download).to eq(fake_xml)
    end

    context "when the worker stops during the storage upload" do
      it_behaves_like "an attachment uploaded before it is attached", :xml_file do
        let(:record) { payment_receipt }
        let(:generate_document) { -> { described_class.call(payment_receipt:, context:) } }
      end
    end

    context "when using temp files" do
      let(:xml_tempfile) { instance_double(Tempfile).as_null_object }

      before do
        allow(Tempfile).to receive(:new).with([payment_receipt.number, ".xml"]).and_return(xml_tempfile)
        allow(xml_tempfile).to receive(:path).and_return(blank_xml_path)
      end

      it "removes the temp file at the end" do
        described_class.call(payment_receipt:, context:)

        expect(xml_tempfile).to have_received(:unlink)
      end

      context "when error happens" do
        before do
          allow(payment_receipt).to receive(:save).and_raise(ActiveRecord::RecordInvalid.new)
        end

        it "always removes the temp file" do
          expect {
            described_class.call(payment_receipt:, context:)
          }.to raise_error(ActiveRecord::RecordInvalid)

          expect(xml_tempfile).to have_received(:unlink)
        end
      end
    end

    context "when the organization is a sandbox" do
      let(:sandbox_organization) { create(:organization, :sandbox, production_organization: organization) }
      # Saved before sandboxes refused e-invoicing, so the XML must still be skipped
      let(:sandbox_billing_entity) do
        build(:billing_entity, organization: sandbox_organization, country: "FR", einvoicing: true).tap { it.save!(validate: false) }
      end
      let(:sandbox_customer) { create(:customer, organization: sandbox_organization, billing_entity: sandbox_billing_entity) }
      let(:sandbox_invoice) do
        create(:invoice, customer: sandbox_customer, organization: sandbox_organization, billing_entity: sandbox_billing_entity)
      end
      let(:payment) { create(:payment, customer: sandbox_customer, payable: sandbox_invoice) }
      let(:payment_receipt) do
        create(:payment_receipt, payment:, organization: sandbox_organization, billing_entity: sandbox_billing_entity)
      end

      it "does not generate the xml" do
        result = described_class.call(payment_receipt:, context:)

        expect(result).to be_success
        expect(result.payment_receipt.xml_file).not_to be_attached
      end

      it_behaves_like "dont generate"

      context "with admin context" do
        let(:context) { "admin" }

        it "does not generate the xml" do
          result = described_class.call(payment_receipt:, context:)

          expect(result).to be_success
          expect(result.payment_receipt.xml_file).not_to be_attached
        end

        it_behaves_like "dont generate"
      end
    end

    context "when cant generate" do
      context "with payment not found" do
        let(:payment_receipt) { nil }

        it "results in error" do
          result = described_class.call(payment_receipt:, context:)

          expect(result).to be_failure
          expect(result.error.error_code).to eq("payment_receipt_not_found")
        end
      end

      context "with already generated a file" do
        before do
          payment_receipt.xml_file.attach(
            io: StringIO.new(File.read(blank_xml_path)),
            filename: "payment_receipt.xml",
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
        let(:billing_entity) { create(:billing_entity, organization:, country: "FR", einvoicing:) }

        it_behaves_like "dont generate"
      end
    end
  end
end
