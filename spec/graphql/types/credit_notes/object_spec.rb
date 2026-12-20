# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::CreditNotes::Object do
  subject { described_class }

  it do
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:billing_entity).of_type("BillingEntity!")
    expect(subject).to have_field(:number).of_type("String!")
    expect(subject).to have_field(:sequential_id).of_type("ID!")

    expect(subject).to have_field(:issuing_date).of_type("ISO8601Date!")

    expect(subject).to have_field(:description).of_type("String")
    expect(subject).to have_field(:reason).of_type("CreditNoteReasonEnum!")

    expect(subject).to have_field(:credit_status).of_type("CreditNoteCreditStatusEnum")
    expect(subject).to have_field(:refund_status).of_type("CreditNoteRefundStatusEnum")

    expect(subject).to have_field(:currency).of_type("CurrencyEnum!")
    expect(subject).to have_field(:taxes_rate).of_type("Float!")

    expect(subject).to have_field(:balance_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:coupons_adjustment_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:wallet_credit_before_tax_adjustment_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:credit_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:refund_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:offset_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:sub_total_excluding_taxes_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:taxes_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:total_amount_cents).of_type("BigInt!")

    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:refunded_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:updated_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:voided_at).of_type("ISO8601DateTime")

    expect(subject).to have_field(:file_url).of_type("String")
    expect(subject).to have_field(:xml_url).of_type("String")
    expect(subject).to have_field(:file_url_expires_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:xml_url_expires_at).of_type("ISO8601DateTime")

    expect(subject).to have_field(:activity_logs).of_type("[ActivityLog!]").with_permission("audit_logs:view")
    expect(subject).to have_field(:applied_taxes).of_type("[CreditNoteAppliedTax!]")
    expect(subject).to have_field(:customer).of_type("Customer!")
    expect(subject).to have_field(:invoice).of_type("Invoice")
    expect(subject).to have_field(:items).of_type("[CreditNoteItem!]!")

    expect(subject).to have_field(:can_be_voided).of_type("Boolean!")

    expect(subject).to have_field(:external_integration_id).of_type("String")
    expect(subject).to have_field(:external_integration_resource_type).of_type("CreditNoteExternalIntegrationResourceTypeEnum")
    expect(subject).to have_field(:integration_syncable).of_type("Boolean!")
  end

  describe "#integration_syncable" do
    subject(:integration_syncable) { described_class.authorized_new(credit_note, context).integration_syncable }

    let(:context) { GraphQL::Query::Context.new(query: GraphQL::Query.new(LagoApiSchema), values: {}) }
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:integration) { create(:quickbooks_integration, organization:) }
    let(:credit_note) { create(:credit_note, customer:, organization:) }

    before do
      integration.update!(sync_credit_notes: true)
      create(:quickbooks_customer, integration:, customer:)
    end

    it { is_expected.to be(true) }

    context "when a refunded credit note has its QuickBooks refund receipt" do
      let(:credit_note) { create(:credit_note, customer:, organization:, credit_amount_cents: 0, refund_amount_cents: 120) }

      before { create(:integration_resource, integration:, syncable: credit_note, resource_type: :refund_receipt) }

      it { is_expected.to be(false) }
    end

    context "when only the credit memo of a split credit note is synced" do
      let(:credit_note) { create(:credit_note, customer:, organization:, credit_amount_cents: 60, refund_amount_cents: 60) }

      before { create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note) }

      it { is_expected.to be(true) }
    end

    context "when both documents of a split credit note are synced" do
      let(:credit_note) { create(:credit_note, customer:, organization:, credit_amount_cents: 60, refund_amount_cents: 60) }

      before do
        create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note)
        create(:integration_resource, integration:, syncable: credit_note, resource_type: :refund_receipt)
      end

      it { is_expected.to be(false) }
    end

    context "with a Xero customer whose refunded credit note is synced" do
      let(:customer) { create(:customer, organization:) }
      let(:xero_integration) { create(:xero_integration, organization:) }
      let(:credit_note) { create(:credit_note, customer:, organization:, credit_amount_cents: 60, refund_amount_cents: 60) }

      before do
        IntegrationCustomers::BaseCustomer.where(customer:).destroy_all
        xero_integration.update!(sync_credit_notes: true)
        create(:xero_customer, integration: xero_integration, customer:)
        create(:integration_resource, integration: xero_integration, syncable: credit_note, resource_type: :credit_note)
      end

      it "needs only the one document Xero syncs" do
        expect(integration_syncable).to be(false)
      end
    end
  end

  describe "#external_integration_id and #external_integration_resource_type" do
    subject(:credit_note_type) { described_class.authorized_new(credit_note, context) }

    let(:context) { GraphQL::Query::Context.new(query: GraphQL::Query.new(LagoApiSchema), values: {}) }
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:integration) { create(:quickbooks_integration, organization:) }
    let(:credit_note) { create(:credit_note, customer:, organization:, credit_amount_cents: 0, refund_amount_cents: 120) }

    before { create(:quickbooks_customer, integration:, customer:) }

    context "when a credit note that only refunds has its QuickBooks refund receipt" do
      before { create(:integration_resource, integration:, syncable: credit_note, resource_type: :refund_receipt, external_id: "1055") }

      it "returns the refund receipt" do
        expect(credit_note_type.external_integration_id).to eq("1055")
        expect(credit_note_type.external_integration_resource_type).to eq("refund_receipt")
      end
    end

    context "when the credit note has both a credit memo and a refund receipt" do
      let(:credit_note) { create(:credit_note, customer:, organization:, credit_amount_cents: 60, refund_amount_cents: 60) }

      before do
        create(:integration_resource, integration:, syncable: credit_note, resource_type: :refund_receipt, external_id: "1055")
        create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note, external_id: "1054")
      end

      it "returns the credit memo" do
        expect(credit_note_type.external_integration_id).to eq("1054")
        expect(credit_note_type.external_integration_resource_type).to eq("credit_note")
      end
    end

    context "when the credit note is not synced" do
      it "returns nothing" do
        expect(credit_note_type.external_integration_id).to be_nil
        expect(credit_note_type.external_integration_resource_type).to be_nil
      end
    end
  end
end
