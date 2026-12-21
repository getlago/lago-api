# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNote do
  subject(:credit_note) do
    create :credit_note, credit_amount_cents: 11000, total_amount_cents: 11000, taxes_amount_cents: 1000,
      taxes_rate: 10.0, precise_taxes_amount_cents: 1000
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:billable_metric) { create_default(:billable_metric) }
  let_it_be(:add_on) { create_default(:add_on) }
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:customer) { create_default(:customer) }

  let(:item) { create(:credit_note_item, credit_note:, precise_amount_cents: 10000, amount_cents: 1000) }

  it_behaves_like "paper_trail traceable"

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to have_one(:metadata).class_name("Metadata::ItemMetadata").dependent(:destroy) }
  it { is_expected.to have_many(:integration_resources) }
  it { is_expected.to have_many(:error_details) }
  it { is_expected.to have_many(:invoice_settlements).with_foreign_key(:source_credit_note_id) }

  describe "Clickhouse associations", clickhouse: true do
    it { is_expected.to have_many(:activity_logs).class_name("Clickhouse::ActivityLog") }
  end

  describe "validations" do
    it { is_expected.to validate_numericality_of(:total_amount_cents).is_greater_than_or_equal_to(0) }
    it { is_expected.to validate_numericality_of(:credit_amount_cents).is_greater_than_or_equal_to(0) }
    it { is_expected.to validate_numericality_of(:refund_amount_cents).is_greater_than_or_equal_to(0) }
    it { is_expected.to validate_numericality_of(:offset_amount_cents).is_greater_than_or_equal_to(0) }
    it { is_expected.to validate_numericality_of(:balance_amount_cents).is_greater_than_or_equal_to(0) }
  end

  describe "constants" do
    it "defines TYPES" do
      expect(described_class::TYPES).to eq(%w[credit refund offset])
    end
  end

  describe "enums" do
    it do
      expect(subject).to define_enum_for(:status).with_values(draft: 0, finalized: 1, deleted: 2)
      expect(subject).to define_enum_for(:credit_status).with_values(available: 0, consumed: 1, voided: 2)
      expect(subject).to define_enum_for(:refund_status)
        .with_values(pending: 0, succeeded: 1, failed: 2)
        .validating(allowing_nil: true)
      expect(subject).to define_enum_for(:reason)
        .with_values(
          duplicated_charge: 0,
          product_unsatisfactory: 1,
          order_change: 2,
          order_cancellation: 3,
          fraudulent_charge: 4,
          other: 5
        )
        .validating
    end
  end

  describe "monetization" do
    let(:credit_note) do
      build(
        :credit_note,
        credit_amount_cents: 100,
        credit_amount_currency: "GBP",
        balance_amount_cents: 90,
        balance_amount_currency: "JPY",
        refund_amount_cents: 80,
        refund_amount_currency: "CHF",
        total_amount_cents: 120,
        total_amount_currency: "USD",
        taxes_amount_cents: 20,
        coupons_adjustment_amount_cents: 10
      )
    end

    it "reads each amount as Money in its currency column" do
      expect(credit_note.credit_amount).to eq(Money.new(100, "GBP"))
      expect(credit_note.balance_amount).to eq(Money.new(90, "JPY"))
      expect(credit_note.refund_amount).to eq(Money.new(80, "CHF"))
      expect(credit_note.total_amount).to eq(Money.new(120, "USD"))
    end

    it "reads the taxes, coupons and sub total amounts in the total amount currency" do
      expect(credit_note.taxes_amount).to eq(Money.new(20, "USD"))
      expect(credit_note.coupons_adjustment_amount).to eq(Money.new(10, "USD"))
      expect(credit_note.sub_total_excluding_taxes_amount.currency.iso_code).to eq("USD")
    end
  end

  describe "sequential_id" do
    let(:invoice) { create(:invoice) }
    let(:customer) { invoice.customer }
    let(:credit_note) { build(:credit_note, invoice:, customer:) }

    it "assigns a sequential_id is present" do
      credit_note.save

      expect(credit_note).to be_valid
      expect(credit_note.sequential_id).to eq(1)
    end

    context "when sequential_id is present" do
      before { credit_note.sequential_id = 3 }

      it "does not replace the sequential_id" do
        credit_note.save

        expect(credit_note).to be_valid
        expect(credit_note.sequential_id).to eq(3)
      end
    end

    context "when credit note already exists" do
      before do
        create(:credit_note, invoice:, sequential_id: 5)
      end

      it "takes the next available id" do
        credit_note.save!

        expect(credit_note).to be_valid
        expect(credit_note.sequential_id).to eq(6)
      end
    end

    context "with credit note on other invoice" do
      before do
        create(:credit_note, sequential_id: 1)
      end

      it "scopes the sequence to the invoice" do
        credit_note.save

        expect(credit_note).to be_valid
        expect(credit_note.sequential_id).to eq(1)
      end
    end
  end

  describe "number" do
    let(:invoice) { create(:invoice, number: "CUST-001") }
    let(:customer) { invoice.customer }
    let(:credit_note) { build(:credit_note, invoice:, customer:) }

    it "generates the credit_note_number" do
      credit_note.save

      expect(credit_note.number).to eq("CUST-001-CN001")
    end
  end

  describe "#xml_url" do
    before do
      credit_note.xml_file.attach(
        io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.xml"))),
        filename: "credit_note.xml",
        content_type: "application/xml"
      )
    end

    it "returns the xml file url" do
      xml_url = credit_note.xml_url

      expect(xml_url).to be_present
      expect(xml_url).to include(ENV["LAGO_API_URL"])
    end
  end

  describe "#currency" do
    let(:credit_note) { build(:credit_note, total_amount_currency: "JPY") }

    it { expect(credit_note.currency).to eq("JPY") }
  end

  describe "#credited?" do
    let(:credit_note) { build(:credit_note, credit_amount_cents: 0) }

    it { expect(credit_note).not_to be_credited }

    context "when credit amount is present" do
      let(:credit_note) { build(:credit_note, credit_amount_cents: 10) }

      it { expect(credit_note).to be_credited }
    end
  end

  describe "#refunded?" do
    let(:credit_note) { build(:credit_note) }

    it { expect(credit_note).not_to be_refunded }
  end

  describe "#refund_amount_cents" do
    let(:credit_note) { build(:credit_note) }

    it { expect(credit_note.refund_amount_cents).to be_zero }
  end

  describe "offset amount" do
    describe "#has_offset?" do
      it "returns false when offset is zero" do
        credit_note = build(:credit_note, offset_amount_cents: 0)
        expect(credit_note).not_to have_offset
      end

      it "returns true when offset is present" do
        credit_note = build(:credit_note, offset_amount_cents: 100)
        expect(credit_note).to have_offset
      end
    end

    describe "#offset_amount_cents" do
      it "defaults to zero" do
        credit_note = build(:credit_note)
        expect(credit_note.offset_amount_cents).to be_zero
      end

      it "returns the set value" do
        credit_note = build(:credit_note, offset_amount_cents: 500)
        expect(credit_note.offset_amount_cents).to eq(500)
      end
    end

    describe "monetization" do
      it "provides offset_amount as a Money object" do
        credit_note = build(:credit_note, offset_amount_cents: 1234, offset_amount_currency: "USD")
        expect(credit_note.offset_amount).to be_a(Money)
        expect(credit_note.offset_amount.cents).to eq(1234)
        expect(credit_note.offset_amount.currency.to_s).to eq("USD")
      end
    end
  end

  describe "invoice_settlements association" do
    it "returns associated invoice settlements" do
      credit_note = create(:credit_note)
      invoice_settlement = create(:invoice_settlement,
        target_invoice: credit_note.invoice, source_credit_note: credit_note,
        settlement_type: :credit_note, amount_cents: 100)

      expect(credit_note.invoice_settlements).to include(invoice_settlement)
      expect(credit_note.invoice_settlements.first.amount_cents).to eq(100)
    end
  end

  describe "#for_credit_invoice?" do
    it "returns true for credit invoices" do
      credit_invoice = create(:invoice, invoice_type: :credit)
      credit_note = build(:credit_note, invoice: credit_invoice)
      expect(credit_note.for_credit_invoice?).to eq(true)
    end

    it "returns false for non-credit invoices" do
      regular_invoice = create(:invoice, invoice_type: :subscription)
      credit_note = build(:credit_note, invoice: regular_invoice)
      expect(credit_note.for_credit_invoice?).to eq(false)
    end
  end

  describe "#voidable?" do
    let(:credit_note) { create(:credit_note, balance_amount_cents:, credit_status:) }
    let(:balance_amount_cents) { 10 }
    let(:credit_status) { :available }

    it { expect(credit_note).to be_voidable }

    context "when balance is consumed" do
      let(:balance_amount_cents) { 0 }

      it { expect(credit_note).not_to be_voidable }
    end

    context "when already voided" do
      let(:credit_status) { :voided }

      it { expect(credit_note).not_to be_voidable }
    end
  end

  context "when calculating depends on related items" do
    before do
      item
      credit_note.reload
    end

    describe "#sub_total_excluding_taxes_amount_cents" do
      it "returs the total amount without the taxes" do
        expect(credit_note.sub_total_excluding_taxes_amount_cents)
          .to eq(credit_note.items.sum(&:precise_amount_cents) - credit_note.precise_coupons_adjustment_amount_cents)
      end
    end

    describe "#precise_total" do
      it "returns the total precise amount including precise taxes" do
        expect(credit_note.precise_total).to eq(11000)
      end
    end

    describe "#rounding_adjustment" do
      it "returns the difference between credit note total and credit note precise total" do
        expect(credit_note.rounding_adjustment).to eq(0)
      end
    end
  end

  describe "#taxes_rounding_adjustment" do
    it "returns the difference between taxes and precise taxes" do
      expect(credit_note.taxes_rounding_adjustment).to eq(0)
    end
  end

  describe "#status_changed_to_finalized?" do
    subject(:method_call) { credit_note.send(:status_changed_to_finalized?) }

    let(:credit_note) { create(:credit_note, status: :draft) }

    context "when status changes from draft to finalized" do
      it "returns true" do
        credit_note.status = :finalized
        expect(subject).to eq(true)
      end
    end

    context "when status changes from finalized to draft" do
      let(:finalized_credit_note) { create(:credit_note, status: :finalized) }

      it "returns false" do
        finalized_credit_note.status = :draft
        expect(subject).to eq(false)
      end
    end

    context "when status remains draft" do
      it "returns false" do
        expect(subject).to eq(false)
      end
    end

    context "when status remains finalized" do
      let(:finalized_credit_note) { create(:credit_note, status: :finalized) }

      it "returns false" do
        expect(subject).to eq(false)
      end
    end

    context "when credit note is new and status is set to finalized" do
      let(:new_credit_note) { build(:credit_note, status: :finalized) }

      it "returns false" do
        expect(subject).to eq(false)
      end
    end

    context "when credit note is new and status is set to draft" do
      let(:new_credit_note) { build(:credit_note, status: :draft) }

      it "returns false" do
        expect(subject).to eq(false)
      end
    end
  end

  describe "#ensure_number" do
    let(:invoice) { create(:invoice, number: "LAG-1234-001") }

    context "when creating a new credit note" do
      let(:credit_note) { build(:credit_note, invoice:, sequential_id: 1) }

      before { credit_note.save! }

      it "generates number" do
        expect(credit_note.number).to eq("LAG-1234-001-CN001")
      end
    end

    context "when credit note already has a number" do
      context "when credit note has a number" do
        let(:credit_note) { create(:credit_note, invoice:, number: "EXISTING-NUMBER") }

        it "does not change existing number on create" do
          expect(credit_note.number).to eq("EXISTING-NUMBER")
        end
      end

      context "when finalizing a draft credit note" do
        let(:credit_note) { create(:credit_note, invoice:, status: :draft, number: "DRAFT-NUMBER", sequential_id: 5) }

        before { credit_note.finalized! }

        it "regenerates the number" do
          expect(credit_note.number).to eq("LAG-1234-001-CN005")
        end
      end
    end

    context "when credit note has no number" do
      let(:credit_note) { create(:credit_note, number: nil, invoice:, sequential_id: 3) }

      it "generates number on update" do
        credit_note.update!(description: "Updated")

        expect(credit_note.number).to eq("LAG-1234-001-CN003")
      end
    end
  end

  describe "#should_sync_credit_note?" do
    subject(:method_call) { credit_note.should_sync_credit_note? }

    let(:credit_note) { create(:credit_note, customer:, organization:, status:, invoice: create(:invoice, customer:, organization:)) }

    let_it_be(:organization) { create_default(:organization) }

    context "when credit note is not finalized" do
      let(:status) { :draft }

      context "without integration customer" do
        let(:customer) { create(:customer, organization:) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration customer" do
        let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }
        let(:integration) { create(:netsuite_integration, organization:, sync_credit_notes:) }

        let_it_be(:customer) { create_default(:customer, organization:) }

        before { integration_customer }

        context "when sync credit notes is true" do
          let(:sync_credit_notes) { true }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when sync credit notes is false" do
          let(:sync_credit_notes) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end
    end

    context "when credit note is finalized" do
      let(:status) { :finalized }

      context "without integration customer" do
        let(:customer) { create(:customer, organization:) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration customer" do
        let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }
        let(:integration) { create(:netsuite_integration, organization:, sync_credit_notes:) }

        let_it_be(:customer) { create_default(:customer, organization:) }

        before { integration_customer }

        context "when sync credit notes is true" do
          let(:sync_credit_notes) { true }

          it "returns true" do
            expect(method_call).to eq(true)
          end
        end

        context "when sync credit notes is false" do
          let(:sync_credit_notes) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "with a QuickBooks integration customer only" do
        let(:integration) { create(:quickbooks_integration, organization:, sync_credit_notes:) }
        let(:customer) { create(:customer, organization:) }

        before { create(:quickbooks_customer, integration:, customer:) }

        context "when sync credit notes is true" do
          let(:sync_credit_notes) { true }

          it "returns true" do
            expect(method_call).to eq(true)
          end
        end

        context "when sync credit notes is false" do
          let(:sync_credit_notes) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "with a non-accounting integration customer only" do
        let(:customer) { create(:customer, organization:) }

        before do
          create(:quickbooks_integration, organization:, sync_credit_notes: true)
          create(:hubspot_customer, integration: create(:hubspot_integration, organization:), customer:, is_default: true)
        end

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "when the customer has two accounting links with different settings" do
        let(:customer) { create(:customer, organization:) }
        let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }
        # NetSuite is the oldest link despite its higher id, so it is the customer's first accounting link.
        let(:netsuite_customer) do
          create(:netsuite_customer, id: link_ids.last, customer:, created_at: 2.days.ago,
            integration: create(:netsuite_integration, organization:, sync_credit_notes: false))
        end
        let(:xero_customer) do
          create(:xero_customer, id: link_ids.first, customer:, is_default: false,
            integration: create(:xero_integration, organization:, sync_credit_notes: true))
        end

        before do
          netsuite_customer
          xero_customer
        end

        it "returns false, following the first link only" do
          expect(method_call).to eq(false)
        end

        context "with multi_connection" do
          let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

          it "returns true when the invoice snapshotted the link that syncs" do
            create(:invoice_connection, invoice: credit_note.invoice, category: :accounting, payment_provider_customer: nil, integration_customer: xero_customer)

            expect(method_call).to eq(true)
          end

          it "returns false when the invoice snapshotted the link that does not sync" do
            create(:invoice_connection, invoice: credit_note.invoice, category: :accounting, payment_provider_customer: nil, integration_customer: netsuite_customer)

            expect(method_call).to eq(false)
          end
        end
      end

      context "when the invoice skipped the accounting connection" do
        let(:customer) { create(:customer, organization:) }

        before do
          integration = create(:netsuite_integration, organization:, sync_credit_notes: true)
          create(:netsuite_customer, integration:, customer:)
          create(:invoice_connection, invoice: credit_note.invoice, category: :accounting, payment_provider_customer: nil, integration_customer: nil)
        end

        it "returns true" do
          expect(method_call).to eq(true)
        end

        context "with multi_connection" do
          let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end
    end

    context "when the credit note is on a product catalog invoice" do
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :contract) }
      let(:credit_note) { create(:credit_note, customer:, organization:, invoice:, status: :finalized) }

      before do
        integration = create(:netsuite_integration, organization:, sync_credit_notes: true)
        create(:netsuite_customer, integration:, customer:)
      end

      it "returns false" do
        expect(method_call).to eq(false)
      end
    end
  end

  context "when taxes are not precise" do
    subject(:credit_note) do
      create :credit_note, credit_amount_cents: 8200, total_amount_cents: 8200, taxes_amount_cents: 1367,
        taxes_rate: 20.0, precise_taxes_amount_cents: 1366.6
    end

    let(:item) { create(:credit_note_item, credit_note:, precise_amount_cents: 6833, amount_cents: 6833) }

    before do
      item
      credit_note.reload
    end

    describe "#precise_total" do
      it "returns the total precise amount including precise taxes" do
        expect(credit_note.precise_total).to eq(8199.6)
      end
    end

    describe "#taxes_rounding_adjustment" do
      it "returns the difference between taxes and precise taxes" do
        expect(credit_note.taxes_rounding_adjustment).to eq(0.4)
      end
    end

    describe "#rounding_adjustment" do
      it "returns the difference between credit note total and credit note precise total" do
        expect(credit_note.rounding_adjustment).to eq(0.4)
      end
    end
  end

  context "when the total was reduced by one cent" do
    subject(:credit_note) do
      create :credit_note, total_amount_cents: 36, credit_amount_cents: 20, refund_amount_cents: 16, taxes_amount_cents: 3,
        precise_taxes_amount_cents: BigDecimal("3.33333"), precise_coupons_adjustment_amount_cents: BigDecimal("66.66667")
    end

    let(:item) { create(:credit_note_item, credit_note:, precise_amount_cents: 100, amount_cents: 100) }

    before do
      item
      credit_note.reload
    end

    describe "#rounding_adjustment" do
      it "returns a negative difference with the precise total" do
        # 36 - (100 - 66.66667 + 3.33333), while the taxes differ by 3 - 3.33333
        expect(credit_note.rounding_adjustment).to eq(BigDecimal("-0.66666"))
      end
    end
  end

  describe "#purchase_order_number" do
    subject(:credit_note) { build(:credit_note, invoice:) }

    let(:invoice) { build(:invoice, purchase_order_number: "PO-123") }

    it "is the purchase order number of the invoice" do
      expect(credit_note.purchase_order_number).to eq("PO-123")
    end

    context "without an invoice" do
      let(:invoice) { nil }

      it { expect(credit_note.purchase_order_number).to be_nil }
    end
  end
end
