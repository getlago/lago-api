# frozen_string_literal: true

require "rails_helper"

RSpec.describe Utils::PdfGenerator do
  subject(:generate_pdf) { I18n.with_locale(locale) { pdf_generator_service.call } }

  let(:pdf_generator_service) { described_class.new(template: "invoices/v2", context: invoice) }
  let(:invoice) { create(:invoice, number: "INV-123 <&>") }
  let(:locale) { :en }
  let(:request_bodies) { [] }
  let(:request_body) { request_bodies.first }
  let(:pdf_response) do
    File.read(Rails.root.join("spec/fixtures/blank.pdf"))
  end

  before do
    stub_request(:post, "#{ENV["LAGO_PDF_URL"]}/forms/chromium/convert/html")
      .with { |request| request_bodies << request.body }
      .to_return(body: pdf_response, status: 200)
  end

  describe ".call" do
    it "generated the document synchronously" do
      expect(generate_pdf.io).to be_present
    end

    it "adds a footer with the document number and page counters" do
      generate_pdf

      expect(request_body).to include('name="file3"; filename="footer.html"')
      expect(request_body).to include("INV-123 &lt;&amp;&gt;")
      expect(request_body).to include('<span class="pageNumber"></span>')
      expect(request_body).to include('<span class="totalPages"></span>')
      expect(request_body).to include('src: local("Inter-Regular");')
      expect(request_body).to include("font-family: Inter, sans-serif;")
      expect(request_body).to match(/name="marginBottom".*0\.6/m)
    end

    context "with a French document locale" do
      let(:locale) { :fr }

      it "uses the localized page counter order" do
        generate_pdf

        expect(request_body).to include(
          'Page <span class="pageNumber"></span> sur <span class="totalPages"></span>'
        )
      end
    end

    context "with a custom footer and bottom margin" do
      let(:pdf_generator_service) do
        described_class.new(
          template: "invoices/v2",
          context: invoice,
          footer: "invoices/product_catalog/footer",
          margin_bottom: "1.0167"
        )
      end

      it "sends that footer and margin" do
        generate_pdf

        expect(request_body).to match(/filename="footer\.html".*color: #525252;.*INV-123/m)
        expect(request_body).to match(/name="marginBottom".*1\.0167/m)
      end
    end

    context "with a credit note" do
      let(:pdf_generator_service) do
        described_class.new(template: "credit_notes/credit_note", context: credit_note)
      end
      let(:credit_note) { create(:credit_note, number: "CN-123") }

      it "adds its number to the footer" do
        generate_pdf

        expect(request_body).to match(/filename="footer\.html".*CN-123/m)
      end
    end
  end

  describe "#render_html" do
    subject(:html) { described_class.new(template:, context: document).render_html }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:, status: :finalized) }
    let(:credit_note) { create(:credit_note, invoice:, customer:, organization:) }
    let(:payment_receipt) { create(:payment_receipt, payment: create(:payment, payable: invoice), organization:) }
    let(:page) { Nokogiri::HTML(html) }
    let(:watermark) { page.css("body > .sandbox-watermark") }

    before do
      create(:invoice_subscription, :boundaries, invoice:, subscription: create(:subscription, organization:, customer:))
      create(:credit_note_item, credit_note:, fee: create(:fee, invoice:))
    end

    [
      [:invoice, "invoices/v4", "Not a valid invoice"],
      [:credit_note, "credit_notes/credit_note", "Not a valid credit note"],
      [:payment_receipt, "payment_receipts/v1", "Not a valid receipt"]
    ].each do |document_name, document_template, notice|
      context "with a #{document_name}" do
        let(:document) { public_send(document_name) }
        let(:template) { document_template }

        it "renders the template without a watermark" do
          expect(html).to eq(Slim::Template.new(Rails.root.join("app/views/templates/#{template}.slim")).render(document))
          expect(html).not_to include("sandbox-watermark")
        end

        context "when the organization is a sandbox" do
          let(:organization) { create(:organization, :sandbox) }

          it "adds the TEST watermark and its notice at the end of the body" do
            expect(watermark.size).to eq(1)
            expect(watermark.at_css(".sandbox-watermark__title").text).to eq("TEST")
            expect(watermark.at_css(".sandbox-watermark__notice").text).to eq("Sandbox · #{notice}")
            expect(page.at_css("body").element_children.last).to eq(watermark.first)
          end
        end
      end
    end

    context "when the organization is a sandbox and the document renders in another locale" do
      let(:organization) { create(:organization, :sandbox) }
      let(:document) { invoice }
      let(:template) { "invoices/v4" }

      it "translates the notice" do
        notice = I18n.with_locale(:fr) { watermark.at_css(".sandbox-watermark__notice").text }

        expect(notice).to eq("Sandbox · Facture non valide")
      end
    end

    context "when the document has no organization" do
      let(:document) { Struct.new(:number, :organization).new("DOC-001", nil) }
      let(:template) { "documents/footer" }

      it "refuses to render it" do
        expect { html }.to raise_error(ArgumentError, "PDF context has no organization")
      end
    end

    context "when a sandbox document has no notice of its own" do
      let(:document) { Struct.new(:number, :organization).new("DOC-001", create(:organization, :sandbox)) }
      let(:template) { "documents/footer" }

      it "falls back to the generic notice" do
        expect(watermark.at_css(".sandbox-watermark__notice").text).to eq("Sandbox · Not a valid document")
      end
    end
  end
end
