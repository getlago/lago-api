# frozen_string_literal: true

require "rails_helper"

RSpec.describe InvoiceMailer do
  subject(:invoice_mailer) { described_class }

  let(:invoice) { create(:invoice, organization:, billing_entity:, fees_amount_cents: 100) }
  let(:organization) { create(:organization) }
  let(:billing_entity) do
    create(
      :billing_entity,
      organization:,
      name: "ACME Corp",
      email: billing_entity_email
    )
  end
  let(:billing_entity_email) { "billing_entity@email.com" }

  before do
    invoice.file.attach(io: File.open(Rails.root.join("spec/fixtures/blank.pdf")), filename: "blank.pdf")
  end

  describe "#created" do
    it_behaves_like "a customer-facing mail" do
      let(:mail) { invoice_mailer.with(invoice:).created }
      let(:subject_line) { "Your Invoice from ACME Corp ##{invoice.number}" }
      let(:original_recipients) { [invoice.customer.email] }
    end

    context "when resent to custom recipients" do
      it_behaves_like "a customer-facing mail" do
        let(:mail) do
          invoice_mailer.with(invoice:, resend: true, to: ["to@example.com"], cc: ["cc@example.com"], bcc: ["bcc@example.com"]).created
        end
        let(:subject_line) { "Your Invoice from ACME Corp ##{invoice.number}" }
        let(:original_recipients) { %w[to@example.com cc@example.com] }
        let(:original_copies) { %w[bcc@example.com] }
      end
    end

    context "when the customer email holds several addresses" do
      before { invoice.customer.update!(email: "first@example.com,second@example.com") }

      it_behaves_like "a customer-facing mail" do
        let(:mail) { invoice_mailer.with(invoice:).created }
        let(:subject_line) { "Your Invoice from ACME Corp ##{invoice.number}" }
        let(:original_recipients) { %w[first@example.com second@example.com] }
      end
    end

    specify do
      mailer = invoice_mailer.with(invoice:).created

      expect(mailer.subject).to eq("Your Invoice from ACME Corp ##{invoice.number}")
      expect(mailer.to).to eq([invoice.customer.email])
      expect(mailer.from).to eq(["noreply@getlago.com"])
      expect(mailer.reply_to).to eq([billing_entity_email])
      expect(mailer.attachments).not_to be_empty
      expect(mailer.attachments.first.filename).to eq("invoice-#{invoice.number}.pdf")
    end

    context "when pdfs are disabled" do
      before { ENV["LAGO_DISABLE_PDF_GENERATION"] = "true" }

      it "does not attach the pdf" do
        mailer = invoice_mailer.with(invoice:).created

        expect(mailer.attachments).to be_empty
      end
    end

    context "with no pdf file" do
      before do
        invoice.file = nil

        allow(Invoices::GeneratePdfService).to receive(:call)
      end

      it "calls the invoice pdf generate service" do
        mailer = invoice_mailer.with(invoice:).created

        expect(mailer.to).not_to be_nil
        expect(Invoices::GeneratePdfService).to have_received(:call).with(invoice:)
      end
    end

    context "when billing_entity email is nil" do
      let(:billing_entity_email) { nil }

      it "returns a mailer with nil values" do
        mailer = invoice_mailer.with(invoice:).created

        expect(mailer.to).to be_nil
      end
    end

    context "when customer email is nil" do
      before do
        invoice.customer.update(email: nil)
      end

      it "returns a mailer with nil values" do
        mailer = invoice_mailer.with(invoice:).created

        expect(mailer.to).to be_nil
      end
    end

    context "when customer email is an empty string" do
      before do
        invoice.customer.update(email: "")
      end

      it "returns a mailer with nil values" do
        mailer = invoice_mailer.with(invoice:).created

        expect(mailer.to).to be_nil
      end
    end

    context "when invoice fees amount is zero" do
      before do
        invoice.update(fees_amount_cents: 0)
      end

      it "returns a mailer with nil values" do
        mailer = invoice_mailer.with(invoice:).created

        expect(mailer.to).to be_nil
      end
    end

    describe "amount breakdown" do
      subject(:mailer) { invoice_mailer.with(invoice:).created }

      let(:invoice) { create(:invoice, organization:, billing_entity:, currency: "USD", **amounts) }
      let(:body) { mailer.html_part&.body&.decoded || mailer.body.decoded }
      let(:rows) { breakdown_rows(body) }
      let(:optional_labels) { ["Usage already billed", "Coupons", "Credit notes", "Free credits", "Prepaid credits"] }
      # No deductions: 5000 fees + 1000 taxes = 6000 total.
      let(:amounts) do
        {
          fees_amount_cents: 5000,
          sub_total_excluding_taxes_amount_cents: 5000,
          taxes_amount_cents: 1000,
          sub_total_including_taxes_amount_cents: 6000,
          total_amount_cents: 6000,
          prepaid_granted_credit_amount_cents: 0,
          prepaid_purchased_credit_amount_cents: 0
        }
      end

      context "with a contract invoice paid by both kinds of wallet" do
        let(:amounts) do
          super().merge(invoice_type: :contract, prepaid_credit_before_tax_amount_cents: 1_000,
            sub_total_excluding_taxes_amount_cents: 4_000, taxes_amount_cents: 800,
            sub_total_including_taxes_amount_cents: 4_800, prepaid_credit_after_tax_amount_cents: 300, total_amount_cents: 4_500)
        end

        it "shows the wallet payments on either side of tax" do
          expect(rows).to eq([
            "Invoice total (incl. tax) $48.00", "Amount due $45.00", "Amount (excl. tax) $50.00",
            "Prepaid credits before tax -$10.00", "Subtotal (excl. tax) $40.00", "Taxes $8.00",
            "Subtotal (incl. tax) $48.00", "Prepaid credits after tax -$3.00", "Total due $45.00"
          ])
        end
      end

      context "with the reference invoice" do
        # 5000 fees - 1000 coupons = 4000; 4000 + 800 taxes = 4800;
        # 4800 - 800 credit notes - 1000 free credits - 3000 prepaid credits = 0 due.
        let(:amounts) do
          {
            fees_amount_cents: 5000,
            coupons_amount_cents: 1000,
            sub_total_excluding_taxes_amount_cents: 4000,
            taxes_amount_cents: 800,
            sub_total_including_taxes_amount_cents: 4800,
            credit_notes_amount_cents: 800,
            prepaid_granted_credit_amount_cents: 1000,
            prepaid_purchased_credit_amount_cents: 3000,
            prepaid_credit_amount_cents: 4000,
            total_amount_cents: 0
          }
        end

        it "renders the header, the totals and every deduction in order" do
          expect(body).to include("Invoice from ACME Corp")
          expect(body).to include("#{invoice.number} · Issued #{I18n.l(invoice.issuing_date, format: :default)}")
          expect(body).not_to include("Invoice Number")
          expect(body).not_to include("Issue Date")
          expect(body).to include("Download invoice for details")
          expect(rows).to eq(
            [
              "Invoice total (incl. tax) $48.00",
              "Amount due $0.00",
              "Amount (excl. tax) $50.00",
              "Coupons -$10.00",
              "Subtotal (excl. tax) $40.00",
              "Taxes $8.00",
              "Subtotal (incl. tax) $48.00",
              "Credit notes -$8.00",
              "Free credits -$10.00",
              "Prepaid credits -$30.00",
              "Total due $0.00"
            ]
          )
        end
      end

      context "without deductions" do
        it "shows the invoice total as the amount due and no deduction row" do
          expect(rows).to eq(
            [
              "Invoice total (incl. tax) $60.00",
              "Amount due $60.00",
              "Amount (excl. tax) $50.00",
              "Subtotal (excl. tax) $50.00",
              "Taxes $10.00",
              "Subtotal (incl. tax) $60.00",
              "Total due $60.00"
            ]
          )
          optional_labels.each { |label| expect(body).not_to include(label) }
        end
      end

      {
        progressive_billing_credit_amount_cents: "Usage already billed -$5.00",
        coupons_amount_cents: "Coupons -$5.00",
        credit_notes_amount_cents: "Credit notes -$5.00",
        prepaid_granted_credit_amount_cents: "Free credits -$5.00",
        prepaid_purchased_credit_amount_cents: "Prepaid credits -$5.00"
      }.each do |field, row|
        context "when only #{field} is positive" do
          let(:amounts) { super().merge(field => 500, :total_amount_cents => 5500) }

          it "renders that deduction row only" do
            expect(rows).to include(row)
            (optional_labels - [row.delete_suffix(" -$5.00")]).each { |label| expect(body).not_to include(label) }
          end
        end
      end

      context "with a coupons total stored on the invoice" do
        let(:amounts) do
          super().merge(coupons_amount_cents: 1000, sub_total_excluding_taxes_amount_cents: 4000,
            sub_total_including_taxes_amount_cents: 5000, total_amount_cents: 5000)
        end

        it "renders a single coupons row with the stored amount" do
          expect(rows.grep(/Coupons/)).to eq(["Coupons -$10.00"])
        end
      end

      context "with progressive billing credit and coupons" do
        # 5000 fees - 500 usage already billed - 300 coupons = 4200; 4200 + 1000 taxes = 5200.
        let(:amounts) do
          super().merge(progressive_billing_credit_amount_cents: 500, coupons_amount_cents: 300,
            sub_total_excluding_taxes_amount_cents: 4200, sub_total_including_taxes_amount_cents: 5200,
            total_amount_cents: 5200)
        end

        it "renders the usage already billed row before the coupons row" do
          expect(rows).to eq(
            [
              "Invoice total (incl. tax) $52.00",
              "Amount due $52.00",
              "Amount (excl. tax) $50.00",
              "Usage already billed -$5.00",
              "Coupons -$3.00",
              "Subtotal (excl. tax) $42.00",
              "Taxes $10.00",
              "Subtotal (incl. tax) $52.00",
              "Total due $52.00"
            ]
          )
        end
      end

      context "with a legacy invoice without the prepaid credits breakdown" do
        let(:amounts) do
          super().merge(prepaid_granted_credit_amount_cents: nil, prepaid_purchased_credit_amount_cents: nil,
            prepaid_credit_amount_cents: 3000, total_amount_cents: 3000)
        end

        it "renders the prepaid credit amount in one row" do
          expect(rows.grep(/credits/)).to eq(["Prepaid credits -$30.00"])
        end
      end

      context "with only the purchased prepaid breakdown set" do
        let(:amounts) do
          super().merge(prepaid_granted_credit_amount_cents: nil, prepaid_purchased_credit_amount_cents: 500,
            prepaid_credit_amount_cents: 9000, total_amount_cents: 5500)
        end

        it "renders the purchased credits and no free credits row" do
          expect(rows.grep(/credits/)).to eq(["Prepaid credits -$5.00"])
          expect(body).not_to include("Free credits")
        end
      end

      context "with only the granted prepaid breakdown set" do
        let(:amounts) do
          super().merge(prepaid_granted_credit_amount_cents: 500, prepaid_purchased_credit_amount_cents: nil,
            prepaid_credit_amount_cents: 9000, total_amount_cents: 5500)
        end

        it "renders the free credits and no prepaid credits row" do
          expect(rows.grep(/credits/)).to eq(["Free credits -$5.00"])
        end
      end

      context "with a legacy invoice without prepaid credits" do
        let(:amounts) do
          super().merge(prepaid_granted_credit_amount_cents: nil, prepaid_purchased_credit_amount_cents: nil,
            prepaid_credit_amount_cents: 0)
        end

        it "renders no prepaid credits row" do
          expect(rows.grep(/credits/)).to be_empty
        end
      end

      context "with a zero prepaid credits breakdown and a stale total prepaid amount" do
        let(:amounts) { super().merge(prepaid_credit_amount_cents: 3000) }

        it "does not fall back to the total prepaid amount" do
          expect(rows.grep(/credits/)).to be_empty
        end
      end

      context "when the invoice was partially paid after finalization" do
        # 4000 due at finalization, 2500 paid since: the email keeps the 4000 total_amount.
        let(:amounts) { super().merge(total_amount_cents: 4000, total_paid_amount_cents: 2500, prepaid_purchased_credit_amount_cents: 2000) }

        it "renders the amount due at finalization" do
          expect(rows).to include("Amount due $40.00", "Total due $40.00")
        end
      end

      context "when the invoice was fully paid after finalization" do
        let(:amounts) { super().merge(total_amount_cents: 4000, total_paid_amount_cents: 4000, prepaid_purchased_credit_amount_cents: 2000) }

        it "renders the amount due at finalization" do
          expect(rows).to include("Amount due $40.00", "Total due $40.00")
        end
      end

      context "with an original advance charges invoice" do
        let(:invoice) do
          create(:invoice, organization:, billing_entity:, currency: "USD", invoice_type: :advance_charges, **amounts)
        end

        it "labels the total as already paid" do
          expect(rows).to include("Already paid $60.00")
          expect(rows.count { it == "Already paid $60.00" }).to eq(2)
          expect(body).not_to include("Amount due")
          expect(body).not_to include("Total due")
        end
      end

      context "with a regenerated advance charges invoice" do
        let(:voided_invoice) { create(:invoice, organization:, billing_entity:, currency: "USD") }
        let(:invoice) do
          create(:invoice, organization:, billing_entity:, currency: "USD", invoice_type: :advance_charges,
            voided_invoice_id: voided_invoice.id, **amounts)
        end

        it "keeps the amount due labels" do
          expect(rows).to include("Amount due $60.00", "Total due $60.00")
          expect(body).not_to include("Already paid")
        end
      end

      context "with a currency without decimals" do
        let(:invoice) { create(:invoice, organization:, billing_entity:, currency: "JPY", **amounts) }

        it "formats amounts with the currency precision" do
          expect(rows).to include("Amount (excl. tax) ¥5,000", "Total due ¥6,000")
        end
      end

      context "with a french customer" do
        let(:customer) { create(:customer, organization:, billing_entity:, document_locale: "fr") }
        let(:invoice) { create(:invoice, organization:, billing_entity:, customer:, currency: "USD", **amounts) }

        after { I18n.locale = I18n.default_locale }

        it "renders the labels and amounts in the customer locale" do
          text = Nokogiri::HTML(body).xpath("//body//text()").map(&:text).join(" ").squish

          expect(text).to include("Montant (HT) 50,00 $", "Montant dû 60,00 $", "Total dû 60,00 $")
          expect(text).not_to include("Amount due", "Total due", "Amount (excl. tax)")
        end
      end
    end
  end

  describe "translations" do
    # Every deduction is positive so that each conditional label renders.
    let(:invoice) do
      create(
        :invoice,
        organization:,
        billing_entity:,
        customer:,
        fees_amount_cents: 5000,
        progressive_billing_credit_amount_cents: 500,
        coupons_amount_cents: 500,
        credit_notes_amount_cents: 500,
        prepaid_granted_credit_amount_cents: 500,
        prepaid_purchased_credit_amount_cents: 500
      )
    end

    after { I18n.locale = I18n.default_locale }

    I18n.available_locales.each do |locale|
      context "with the #{locale} document locale" do
        let(:customer) { create(:customer, organization:, billing_entity:, document_locale: locale.to_s) }

        it "renders no missing translation" do
          mailer = invoice_mailer.with(invoice:).created

          expect(mailer.subject).not_to include("Translation missing")
          expect(mailer.body.encoded).not_to include("Translation missing")
          expect(mailer.html_part.body.decoded).not_to include("Translation missing")
        end
      end
    end
  end
end
