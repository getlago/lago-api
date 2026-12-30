# frozen_string_literal: true

require "rails_helper"
require "open3"
require "rake"

RSpec.describe "migrations:backfill_fee_precise_amounts" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["migrations:backfill_fee_precise_amounts"] }
  let(:organization_id) { organization.id }
  let(:dry_run) { nil }
  let(:cutoff) { Time.utc(2024, 9, 6) }
  let(:fee_attributes) do
    {
      invoice:, subscription:, created_at: cutoff - 1.second, units: 1,
      amount_cents: 7, precise_amount_cents: 0, precise_unit_amount: "0.07",
      taxes_rate: 20, taxes_amount_cents: 1, taxes_precise_amount_cents: 0
    }
  end
  let(:fee) { create(:fee, **fee_attributes) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }
  let_it_be(:subscription) { create_default(:subscription) }
  let_it_be(:invoice, refind: true) { create(:invoice, customer:, issuing_date: Date.new(2024, 5, 31)) }

  around do |example|
    previous = ENV.values_at("ORGANIZATION_ID", "DRY_RUN")
    ENV["ORGANIZATION_ID"] = organization_id
    ENV["DRY_RUN"] = dry_run
    example.run
  ensure
    ENV["ORGANIZATION_ID"], ENV["DRY_RUN"] = previous
  end

  before do
    Rake.application.rake_require("tasks/migrations/backfill_fee_precise_amounts")
    Rake::Task.define_task(:environment)
    task.reenable
    fee
  end

  context "with the default dry run" do
    let(:untaxed_fee) { create(:fee, **fee_attributes, created_at: cutoff - 2.seconds, amount_cents: 3, taxes_amount_cents: 0) }
    let(:fractional_tax_fee) { create(:fee, **fee_attributes, created_at: cutoff - 3.seconds, taxes_precise_amount_cents: "1.4") }

    before do
      untaxed_fee
      fractional_tax_fee
    end

    it "lists each proposed change without writing" do
      expected = <<~OUTPUT
        [DRY RUN] organization=#{organization.id}
        fee=#{fractional_tax_fee.id} precise_amount_cents=7 taxes_precise_amount_cents=1.4
        fee=#{untaxed_fee.id} precise_amount_cents=3 taxes_precise_amount_cents=0
        fee=#{fee.id} precise_amount_cents=7 taxes_precise_amount_cents=1
        Fees to update: 3
      OUTPUT

      expect { task.invoke }.to output(expected).to_stdout
        .and not_change { [fee, untaxed_fee, fractional_tax_fee].map { it.reload.attributes } }
    end
  end

  context "without an organization" do
    let(:organization_id) { nil }

    it "refuses to run across organizations" do
      expect { task.invoke }.to raise_error(ArgumentError, "ORGANIZATION_ID must identify an existing organization")
    end
  end

  context "with DRY_RUN=false" do
    let(:dry_run) { "false" }

    it "copies rounded cents once and leaves the original amounts unchanged" do
      expect { task.invoke }.to output(/Fees updated: 1/).to_stdout
      expect(fee.reload).to have_attributes(amount_cents: 7, precise_amount_cents: 7,
        taxes_amount_cents: 1, taxes_precise_amount_cents: 1)

      task.reenable
      expect { task.invoke }.to output(/Fees updated: 0/).to_stdout.and not_change { fee.reload.attributes }
    end

    context "with a precise tax already set" do
      let(:fee_attributes) { super().merge(taxes_precise_amount_cents: "1.4") }

      it "preserves the fractional tax" do
        expect { task.invoke }.to output(/Fees updated: 1/).to_stdout
        expect(fee.reload).to have_attributes(precise_amount_cents: 7, taxes_precise_amount_cents: "1.4".to_d)
      end
    end

    context "when a single timestamp spans multiple batches" do
      before do
        Fee.insert_all!(Array.new(1_000, fee.attributes.except("id"))) # rubocop:disable Rails/SkipsModelValidations
      end

      it "includes every fee exactly once" do
        expect { task.invoke }.to output(/Fees updated: 1001/).to_stdout
        expect(organization.fees.where(precise_amount_cents: 7, taxes_precise_amount_cents: 1).count).to eq(1_001)
      end
    end

    context "with fees outside the repair scope" do
      let(:other_customer) { create(:customer, organization: create(:organization)) }
      let(:other_invoice) { create(:invoice, customer: other_customer) }
      let(:excluded_fees) do
        [
          create(:fee, **fee_attributes, created_at: cutoff),
          create(:fee, **fee_attributes, created_at: cutoff + 1.year, true_up_parent_fee: fee),
          create(:fee, **fee_attributes, precise_amount_cents: "6.95"),
          create(:fee, **fee_attributes, amount_cents: 0),
          create(:fee, **fee_attributes, amount_cents: -1),
          create(:fee, **fee_attributes, deleted_at: cutoff),
          create(:fee, **fee_attributes, invoice: other_invoice, subscription: create(:subscription, customer: other_customer))
        ]
      end

      it "only repairs positive, kept fees with missing precision created before the cutoff in this organization" do
        original = excluded_fees.map(&:attributes)
        expect { task.invoke }.to output(/Fees updated: 1/).to_stdout
        expect(excluded_fees.map { it.reload.attributes }).to eq(original)
      end
    end

    context "with a credit note on the old fee" do
      let(:credits) { {fee => 7} }
      let(:coupon_cents) { 0 }
      let(:tax_cents) { 1 }
      let(:credit_note) do
        total = credits.values.sum - coupon_cents + tax_cents
        create(:credit_note, invoice:, customer:, total_amount_cents: total, credit_amount_cents: total,
          precise_coupons_adjustment_amount_cents: coupon_cents, taxes_amount_cents: tax_cents, precise_taxes_amount_cents: tax_cents)
      end
      let(:ubl) { Nokogiri::XML(EInvoices::CreditNotes::Ubl::CreateService.call!(credit_note:).xml) }
      let(:cii) { Nokogiri::XML(EInvoices::CreditNotes::Cii::CreateService.call!(credit_note:).xml) }

      before do
        invoice.billing_entity.update!(country: "FR", einvoicing: true)
        credits.each do |credited_fee, amount_cents|
          create(:credit_note_item, credit_note:, fee: credited_fee, amount_cents:, precise_amount_cents: amount_cents)
        end
        task.invoke
        credit_note.reload
      end

      it "exports the full credit and taxable basis in both formats" do
        expect(ubl).to contains_xml_node("//cbc:CreditedQuantity").with_value("-1.00")
        expect(ubl).to contains_xml_node("//cac:CreditNoteLine/cbc:LineExtensionAmount").with_value("-0.07")
        expect(ubl).to contains_xml_node("//cbc:TaxableAmount").with_value("-0.07")
        expect(ubl).to contains_xml_node("//cac:TaxSubtotal/cac:TaxCategory/cbc:Percent").with_value("20.00")
        expect(cii).to contains_xml_node("//ram:BilledQuantity").with_value("-1.0")
        expect(cii).to contains_xml_node("//ram:BasisAmount").with_value("-0.07")
      end

      context "when generating the missing files" do
        before { stub_pdf_generation(pdf: File.binread(Rails.root.join("spec/fixtures/blank.pdf"))) }

        it "attaches the XML and PDF with Factur-X and enqueues the webhook once" do
          2.times { CreditNotes::GenerateDocumentsJob.perform_now(credit_note.reload) }

          expect(credit_note.xml_file).to be_attached
          expect(credit_note.file).to be_attached
          credit_note.file.open do |file|
            expect(Open3.capture3("pdfcpu", "attachments", "list", file.path).first).to include("factur-x.xml")
          end
          expect(SendWebhookJob).to have_been_enqueued.with("credit_note.generated", credit_note).once
        end
      end

      context "with a partial credit" do
        let(:credits) { {fee => 3} }

        it "prorates the UBL quantity and keeps the original CII quantity" do
          expect(ubl).to contains_xml_node("//cbc:CreditedQuantity").with_value("-0.43") # -3/7 of one unit
          expect(ubl).to contains_xml_node("//cbc:TaxableAmount").with_value("-0.03")
          expect(cii).to contains_xml_node("//ram:BilledQuantity").with_value("-1.0")
          expect(cii).to contains_xml_node("//ram:BasisAmount").with_value("-0.03")
        end
      end

      context "with a coupon" do
        let(:coupon_cents) { 2 }
        let(:fee_attributes) { super().merge(precise_coupons_amount_cents: coupon_cents) }

        it "deducts the coupon from the taxable basis in both formats" do
          expect(ubl).to contains_xml_node("//cac:AllowanceCharge/cbc:Amount").with_value("0.02")
          expect(ubl).to contains_xml_node("//cbc:TaxableAmount").with_value("-0.05")
          expect(cii).to contains_xml_node("//ram:SpecifiedTradeAllowanceCharge/ram:ActualAmount").with_value("0.02")
          expect(cii).to contains_xml_node("//ram:BasisAmount").with_value("-0.05")
        end
      end

      context "with provider taxes" do
        let(:fee_attributes) { super().merge(amount_cents: 100, precise_unit_amount: 1, taxes_amount_cents: 20) }
        let(:second_fee) { create(:fee, **fee_attributes, taxes_rate: 10, taxes_amount_cents: 10) }
        let(:credits) { {fee => 25, second_fee => 100} }
        let(:tax_cents) { 5 + 10 } # One quarter of 20 cents and all 10 cents.

        before do
          [10, 20].each do |rate|
            create(:invoice_applied_tax, invoice:, tax: nil, tax_rate: rate, taxable_base_amount_cents: 100, amount_cents: rate)
          end
        end

        it "allocates the tax by credited share in both formats" do
          expect(ubl.xpath("//cac:TaxSubtotal/cbc:TaxAmount").map(&:text)).to eq(%w[-0.10 -0.05])
          expect(cii.xpath("//ram:ApplicableTradeTax/ram:CalculatedAmount").map(&:text)).to eq(%w[-0.10 -0.05])
        end
      end
    end
  end
end
