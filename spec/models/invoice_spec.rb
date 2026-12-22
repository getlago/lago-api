# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoice do
  subject(:invoice) { create(:invoice, organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:billable_metric) { create_default(:billable_metric) }
  let_it_be(:add_on) { create_default(:add_on) }

  it_behaves_like "paper_trail traceable"
  it_behaves_like "a model with a purchase order number"

  describe "associations" do
    it do
      expect(invoice).to belong_to(:customer)
      expect(invoice).to belong_to(:organization)
      expect(invoice).to have_many(:fees)
      expect(invoice).to have_many(:credits)
      expect(invoice).to have_many(:wallet_transactions)
      expect(invoice).to have_many(:invoice_subscriptions)
      expect(invoice).to have_many(:subscriptions).through(:invoice_subscriptions)
      expect(invoice).to have_many(:plans).through(:subscriptions)
      expect(invoice).to have_many(:metadata).class_name("Metadata::InvoiceMetadata").dependent(:destroy)
      expect(invoice).to have_many(:credit_notes)
      expect(invoice).to have_many(:applied_taxes).class_name("Invoice::AppliedTax").dependent(:destroy)
      expect(invoice).to have_many(:taxes).through(:applied_taxes)
      expect(invoice).to have_many(:customer_payments).class_name("Payment")
      expect(invoice).to have_one(:applied_wallet_expiration)
      expect(invoice).to have_many(:applied_invoice_custom_sections)
      expect(invoice).to have_one_attached(:file)
      expect(invoice).to have_one_attached(:xml_file)
      expect(invoice).to have_many(:billing_operations)
      expect(invoice).to have_many(:contract_fees).class_name("Fee")
      expect(invoice).to have_many(:catalog_fees).class_name("Fee")
      expect(invoice).to have_one(:purchased_catalog_wallet_transaction).class_name("CatalogWalletTransaction").inverse_of(:invoice)
      expect(invoice).to have_many(:contracts).through(:contract_fees)
      expect(invoice).to belong_to(:x402_connection).class_name("X402::Connection").optional
      expect(invoice).to have_many(:x402_settlements).class_name("X402::Settlement").inverse_of(:invoice)
    end

    it "returns contracts represented by contract fees" do
      contract = create(:contract, organization:, customer: invoice.customer)
      contract_rate_card = create(:contract_rate_card, organization:, contract:)
      rate = create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
      create(:product_fee, invoice:, contract:, contract_rate_card:, rate_card_rate: rate, organization:)

      expect(invoice.contracts).to eq([contract])
    end

    it "declares the polymorphic associations" do
      expect(described_class.reflect_on_association(:payments).options).to include(as: :payable)
      expect(described_class.reflect_on_association(:customer_payments).options).to include(as: :payable)
      expect(described_class.reflect_on_association(:integration_resources).options).to include(as: :syncable)
      expect(described_class.reflect_on_association(:error_details).options).to include(as: :owner)
      expect(described_class.reflect_on_association(:activity_logs).options).to include(as: :resource)
    end

    it "returns a discarded customer" do
      invoice.customer.discard!

      expect(described_class.find(invoice.id).customer).to eq(invoice.customer)
    end

    describe "customer_payments" do
      let(:older_payment) { create(:payment, payable: invoice, payable_payment_status: "succeeded", updated_at: 2.days.ago) }
      let(:newer_payment) { create(:payment, payable: invoice, payable_payment_status: "succeeded", updated_at: 1.day.ago) }

      before do
        older_payment
        newer_payment
        create(:payment)
      end

      it "returns the invoice payments, last updated first" do
        expect(invoice.customer_payments).to eq([newer_payment, older_payment])
      end
    end

    it "returns only the entry the purchase bought as its purchased entry" do
      wallet = create(:catalog_wallet, organization:)
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: wallet, invoice:)
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice:, purchase_amount_cents: 0)
      bought = create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice:, purchase_amount_cents: 8_000)

      expect(invoice.purchased_catalog_wallet_transaction).to eq(bought)
    end
  end

  describe "enums" do
    it do
      expect(invoice).to define_enum_for(:invoice_type)
        .with_values(subscription: 0, add_on: 1, credit: 2, one_off: 3, advance_charges: 4, progressive_billing: 5, contract: 6, credit_purchase: 7)
      expect(invoice).to define_enum_for(:payment_status)
        .with_values(pending: 0, succeeded: 1, failed: 2)
        .with_prefix(:payment)
      expect(invoice).to define_enum_for(:status)
        .with_values(draft: 0, finalized: 1, voided: 2, generating: 3, failed: 4, open: 5, closed: 6, pending: 7, deleted: 8)
      expect(invoice).to define_enum_for(:tax_status)
        .backed_by_column_of_type(:enum)
        .with_values(pending: "pending", succeeded: "succeeded", failed: "failed")
        .with_prefix(:tax)
      expect(invoice).to define_enum_for(:progressive_billing_trigger)
        .backed_by_column_of_type(:enum)
        .validating(allowing_nil: true)
        .with_values(usage_threshold: "usage_threshold", wallet_expiration: "wallet_expiration")
        .with_prefix(:triggered_by)
    end

    it "casts the PostgreSQL enums as strings" do
      expect(described_class.type_for_attribute(:tax_status).type).to eq(:string)
      expect(described_class.type_for_attribute(:progressive_billing_trigger).type).to eq(:string)
    end
  end

  it "ignores the negative_amount_cents column" do
    expect(described_class.ignored_columns).to include("negative_amount_cents")
    expect(described_class.column_names).not_to include("negative_amount_cents")
  end

  it { is_expected.to have_many(:integration_resources) }
  it { is_expected.to have_many(:error_details).dependent(:destroy) }

  it { is_expected.to have_many(:progressive_billing_credits).class_name("Credit").with_foreign_key(:progressive_billing_invoice_id) }

  it { is_expected.to have_many(:applied_payment_requests).class_name("PaymentRequest::AppliedInvoice") }
  it { is_expected.to have_many(:payment_requests).through(:applied_payment_requests) }
  it { is_expected.to have_many(:payments) }
  it { is_expected.to have_many(:payment_receipts).through(:payments) }
  it { is_expected.to have_many(:invoice_settlements).with_foreign_key(:target_invoice_id) }

  it { is_expected.to have_many(:applied_usage_thresholds) }
  it { is_expected.to have_many(:usage_thresholds).through(:applied_usage_thresholds) }
  it { is_expected.to have_one(:regenerated_invoice).class_name("Invoice").with_foreign_key(:voided_invoice_id) }
  it { is_expected.to have_many(:invoice_connections).dependent(:destroy) }
  it { is_expected.to have_one(:payment_connection).class_name("InvoiceConnection") }
  it { is_expected.to have_one(:tax_connection).class_name("InvoiceConnection") }
  it { is_expected.to have_one(:accounting_connection).class_name("InvoiceConnection") }
  it { is_expected.to have_one(:crm_connection).class_name("InvoiceConnection") }

  describe "per-category connection snapshots" do
    subject(:invoice) { create(:invoice, organization:, customer:) }

    let(:customer) { create(:customer, organization:) }
    let!(:payment) { create(:invoice_connection, invoice:, organization:, category: :payment) }
    let!(:tax) do
      create(:invoice_connection, invoice:, organization:, category: :tax, payment_provider_customer: nil,
        integration_customer: create(:anrok_customer, customer:, organization:))
    end

    it "exposes each snapshot by category" do
      expect(invoice.payment_connection).to eq(payment)
      expect(invoice.tax_connection).to eq(tax)
      expect(invoice.accounting_connection).to be_nil
      expect(invoice.crm_connection).to be_nil
    end
  end

  describe "Clickhouse associations", clickhouse: true do
    it { is_expected.to have_many(:activity_logs).class_name("Clickhouse::ActivityLog") }
  end

  it { is_expected.to belong_to(:billing_entity).optional }
  it { is_expected.to belong_to(:payment_method).optional }

  it "has fixed status mapping" do
    expect(described_class::VISIBLE_STATUS).to match(draft: 0, finalized: 1, voided: 2, failed: 4, pending: 7)
    expect(described_class::INVISIBLE_STATUS).to match(generating: 3, open: 5, closed: 6, deleted: 8)
    expect(described_class::STATUS).to match(draft: 0, finalized: 1, voided: 2, generating: 3, failed: 4, open: 5, closed: 6, pending: 7, deleted: 8)
  end

  describe "deleted status" do
    it "is invisible and not a generated status" do
      invoice = create(:invoice, :deleted)

      expect(invoice).to be_invisible
      expect(described_class.invisible).to include(invoice)
      expect(described_class.visible).not_to include(invoice)
      expect(described_class::GENERATED_INVOICE_STATUSES).not_to include("deleted")
    end

    it "can be reached from draft but not from finalized" do
      draft = create(:invoice, :draft)
      finalized = create(:invoice, status: :finalized)

      expect(draft.may_mark_as_deleted?).to be(true)
      expect(finalized.may_mark_as_deleted?).to be(false)
    end
  end

  describe "validation" do
    it do
      expect(invoice).to validate_presence_of(:issuing_date)
      expect(invoice).to validate_presence_of(:currency)
      expect(invoice).to validate_numericality_of(:total_amount_cents).is_greater_than_or_equal_to(0)
    end

    describe "of timezone" do
      it "accepts a known timezone or nil" do
        invoice.timezone = "Europe/Paris"
        expect(invoice).to be_valid

        invoice.timezone = nil
        invoice.valid?
        expect(invoice.errors[:timezone]).to be_empty
      end

      it "refuses an unknown timezone" do
        invoice.timezone = "Mars/Olympus"

        expect(invoice).not_to be_valid
        expect(invoice.errors.details[:timezone]).to eq([{error: :invalid_timezone}])
      end
    end

    describe "of payment dispute lost absence" do
      context "when invoice is finalized" do
        let(:invoice) { create(:invoice) }

        specify do
          expect(invoice).not_to validate_absence_of(:payment_dispute_lost_at)
        end
      end

      context "when invoice is voided" do
        let(:invoice) { create(:invoice, :voided) }

        specify do
          expect(invoice).not_to validate_absence_of(:payment_dispute_lost_at)
        end
      end

      context "when invoice is pending" do
        let(:invoice) { create(:invoice, :pending) }

        specify do
          expect(invoice).to validate_absence_of(:payment_dispute_lost_at)
        end
      end

      context "when invoice is draft" do
        let(:invoice) { create(:invoice, :draft) }

        specify do
          expect(invoice).to validate_absence_of(:payment_dispute_lost_at)
        end
      end

      context "when invoice is failed" do
        let(:invoice) { create(:invoice, :failed) }

        specify do
          expect(invoice).to validate_absence_of(:payment_dispute_lost_at)
        end
      end

      context "when invoice is invisible" do
        let(:invoice) { create(:invoice, :invisible) }

        specify do
          expect(invoice).to validate_absence_of(:payment_dispute_lost_at)
        end
      end
    end

    describe "x402_connection validation" do
      subject(:invoice) { build(:invoice, organization:, x402_connection_id: connection.id) }

      let(:connection) { create(:x402_connection, organization:) }

      before { invoice.valid? }

      it { expect(invoice.errors.messages[:x402_connection]).to be_empty }

      context "with a connection of another organization" do
        let(:connection) { create(:x402_connection, organization: create(:organization)) }

        it { expect(invoice.errors.messages[:x402_connection]).to eq(["must_belong_to_same_organization"]) }
      end

      context "with a discarded connection of another organization" do
        let(:connection) { create(:x402_connection, :discarded, organization: create(:organization)) }

        it { expect(invoice.errors.messages[:x402_connection]).to eq(["must_belong_to_same_organization"]) }
      end
    end
  end

  describe "x402_connection" do
    subject(:invoice) { create(:invoice, organization:, x402_connection_id: connection.id) }

    let(:connection) { create(:x402_connection, :discarded, organization:) }

    it "reads a discarded connection as none" do
      reloaded = described_class.find(invoice.id)

      expect(reloaded.x402_connection).to be_nil
      expect(reloaded.x402_connection_id).to eq(connection.id)
    end

    context "with an unknown connection" do
      subject(:invoice) { build(:invoice, organization:, x402_connection_id: SecureRandom.uuid) }

      it { expect { invoice.save! }.to raise_error(ActiveRecord::InvalidForeignKey) }
    end
  end

  describe "x402_payment_token uniqueness" do
    subject(:duplicate) { build(:invoice, organization:, x402_payment_token:) }

    let(:x402_payment_token) { "x402-token" }
    let(:existing_token) { "x402-token" }

    before { create(:invoice, organization:, x402_payment_token: existing_token) }

    it "refuses a second invoice with the token" do
      expect { duplicate.save! }.to raise_error(ActiveRecord::RecordNotUnique, /index_invoices_on_x402_payment_token/)
    end

    context "without a token" do
      let(:x402_payment_token) { nil }
      let(:existing_token) { nil }

      it { expect(duplicate.save).to be(true) }
    end
  end

  describe "#x402_payment_refusal" do
    subject(:x402_payment_refusal) { invoice.x402_payment_refusal }

    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, organization:, customer:, currency: "USD", total_amount_cents: 1_000) }
    let(:wallet) { create(:wallet, customer:, currency: "USD", x402_enabled: true) }

    before { wallet }

    it { is_expected.to be_nil }

    context "with an open credit invoice" do
      let(:invoice) { create(:invoice, :open, :credit, organization:, customer:, currency: "USD", total_amount_cents: 1_000) }

      it { is_expected.to eq("invalid_invoice_status_or_payment_status") }
    end

    context "with a draft invoice" do
      let(:invoice) { create(:invoice, :draft, organization:, customer:, currency: "USD", total_amount_cents: 1_000) }

      it { is_expected.to eq("invalid_invoice_status_or_payment_status") }
    end

    context "with a voided invoice" do
      let(:invoice) { create(:invoice, :voided, organization:, customer:, currency: "USD", total_amount_cents: 1_000) }

      it { is_expected.to eq("invalid_invoice_status_or_payment_status") }
    end

    context "with a paid invoice" do
      let(:invoice) do
        create(:invoice, organization:, customer:, currency: "USD", total_amount_cents: 1_000, payment_status: "succeeded")
      end

      it { is_expected.to eq("invalid_invoice_status_or_payment_status") }
    end

    context "with a failed payment" do
      let(:invoice) do
        create(:invoice, organization:, customer:, currency: "USD", total_amount_cents: 1_000, payment_status: "failed")
      end

      it { is_expected.to be_nil }
    end

    context "with nothing left to pay" do
      let(:invoice) do
        create(:invoice, organization:, customer:, currency: "USD", total_amount_cents: 1_000, total_paid_amount_cents: 1_000)
      end

      it { is_expected.to eq("invalid_invoice_status_or_payment_status") }
    end

    context "with a non-USD invoice" do
      let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: 1_000) }

      it { is_expected.to eq("invoice_currency_not_supported") }
    end

    context "without an x402 wallet" do
      let(:wallet) { create(:wallet, customer:, currency: "USD") }

      it { is_expected.to eq("wallet_not_x402_enabled") }
    end

    context "with a terminated x402 wallet" do
      let(:wallet) { create(:wallet, :terminated, customer:, currency: "USD", x402_enabled: true) }

      it { is_expected.to eq("wallet_not_x402_enabled") }
    end

    context "with a pending x402 attempt" do
      before { create(:x402_settlement, :invoice_payment, :pending, invoice:) }

      it { is_expected.to eq("invoice_payment_pending") }
    end

    context "with a failed x402 attempt" do
      before { create(:x402_settlement, :invoice_payment, :failed, invoice:) }

      it { is_expected.to be_nil }
    end

    context "with a settled x402 attempt" do
      before { create(:x402_settlement, :invoice_payment, invoice:) }

      it { is_expected.to eq("invoice_payment_pending") }
    end

    context "with a settled x402 attempt recorded as a payment" do
      before { create(:x402_settlement, :invoice_payment, invoice:, payment: create(:payment, payable: invoice)) }

      it { is_expected.to be_nil }
    end

    context "with the credit invoice of an x402 credit purchase" do
      let(:invoice) { create(:invoice, :credit, organization:, customer:, currency: "USD", total_amount_cents: 1_000) }

      before { create(:wallet_transaction, wallet:, invoice:, source: :x402) }

      it { is_expected.to eq("invoice_payment_pending") }
    end

    context "with the credit invoice of a manual credit purchase" do
      let(:invoice) { create(:invoice, :credit, organization:, customer:, currency: "USD", total_amount_cents: 1_000) }

      before { create(:wallet_transaction, wallet:, invoice:, source: :manual) }

      it { is_expected.to be_nil }
    end
  end

  describe "#x402_payment_eligible?" do
    subject(:x402_payment_eligible?) { invoice.x402_payment_eligible? }

    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, organization:, customer:, currency: "USD", total_amount_cents: 1_000) }

    before { create(:wallet, customer:, currency: "USD", x402_enabled: true) }

    it { is_expected.to be(true) }

    context "with a non-USD invoice" do
      let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: 1_000) }

      it { is_expected.to be(false) }
    end
  end

  describe "#x402_payment_url" do
    subject(:x402_payment_url) { invoice.x402_payment_url }

    let(:invoice) { build(:invoice, organization:, x402_payment_token: "ab" * 32) }
    let(:api_url) { "https://api.example.com" }

    before { stub_const("ENV", ENV.to_hash.merge("LAGO_API_URL" => api_url)) }

    it { is_expected.to eq("https://api.example.com/api/v1/x402/invoice_payments/#{"ab" * 32}") }

    context "with a trailing slash on LAGO_API_URL" do
      let(:api_url) { "https://api.example.com/" }

      it { is_expected.to eq("https://api.example.com/api/v1/x402/invoice_payments/#{"ab" * 32}") }
    end

    context "without a token" do
      let(:invoice) { build(:invoice, organization:) }

      it { is_expected.to be_nil }
    end
  end

  it_behaves_like "a model with a purchase order number" do
    subject { build(:invoice) }
  end

  describe "finalized_at" do
    let(:invoice) { create(:invoice, :draft) }

    it "is set when the invoice is finalized" do
      freeze_time do
        invoice.finalized!

        expect(invoice.finalized_at).to eq(Time.current)
      end
    end

    context "when the invoice is a closed credit purchase" do
      let(:invoice) { create(:invoice, :credit_purchase, status: :closed) }

      it "is set when the invoice is finalized" do
        expect(invoice.finalized_at).to be_nil

        freeze_time do
          invoice.finalized!

          expect(invoice.finalized_at).to eq(Time.current)
        end
      end
    end
  end

  describe "#progressive_billing_last_applied_usage_threshold" do
    context "when invoice is progressive billing" do
      let(:invoice) { create(:invoice, invoice_type: :progressive_billing) }

      it "returns the last applied usage threshold" do
        create(:applied_usage_threshold, invoice:, organization:, created_at: 2.days.ago)
        applied_usage_threshold = create(:applied_usage_threshold, invoice:, organization:, created_at: 1.day.ago)

        expect(invoice.progressive_billing_last_applied_usage_threshold).to eq(applied_usage_threshold)
      end

      it "returns nil when no applied usage threshold exists" do
        expect(invoice.progressive_billing_last_applied_usage_threshold).to be_nil
      end
    end

    context "when invoice is not progressive billing" do
      it "returns nil" do
        create(:applied_usage_threshold, invoice:, organization:)

        expect(invoice.progressive_billing_last_applied_usage_threshold).to be_nil
      end
    end
  end

  describe "sequential_id" do
    let(:customer) { create(:customer, organization:) }
    let(:billing_entity) { customer.billing_entity }

    let(:invoice) do
      build(:invoice, customer:, organization:, billing_entity:, billing_entity_sequential_id: nil, organization_sequential_id: 0, status: :generating)
    end

    it "assigns a sequential id, billing entity sequential id and organization sequential id to a new invoice" do
      invoice.save!
      invoice.finalized!

      expect(invoice).to be_valid
      expect(invoice.sequential_id).to eq(1)
      expect(invoice.billing_entity_sequential_id).to be_nil
      expect(invoice.organization_sequential_id).to be_zero
    end

    context "when sequential_id, billing_entity_sequential_id and organization_sequential_id are present" do
      before do
        invoice.sequential_id = 3
        invoice.billing_entity_sequential_id = 2
        invoice.organization_sequential_id = 5
      end

      it "does not replace the sequential_id, billing_entity_sequential_id and organization_sequential_id" do
        invoice.save!
        invoice.finalized!

        expect(invoice).to be_valid
        expect(invoice.sequential_id).to eq(3)
        expect(invoice.billing_entity_sequential_id).to eq(2)
        expect(invoice.organization_sequential_id).to eq(5)
      end
    end

    context "when customer already has invoices" do
      before do
        create(:invoice, customer:, organization:, billing_entity:, sequential_id: 1, billing_entity_sequential_id: 1, organization_sequential_id: 0)
        create(:invoice, customer:, organization:, billing_entity:, sequential_id: 2, billing_entity_sequential_id: 2, organization_sequential_id: 0)
      end

      it "takes the next available id" do
        invoice.save!
        invoice.finalized!

        expect(invoice).to be_valid
        expect(invoice.sequential_id).to eq(3)
        expect(invoice.billing_entity_sequential_id).to be_nil
        expect(invoice.organization_sequential_id).to be_zero
      end
    end

    context "with invoices in other billing entities" do
      let(:billing_entity_2) { create(:billing_entity, organization:) }

      before do
        create(:invoice, organization:, billing_entity: billing_entity_2, sequential_id: 1, billing_entity_sequential_id: 1, organization_sequential_id: 0)
        create(:invoice, organization:, billing_entity: billing_entity_2, sequential_id: 2, billing_entity_sequential_id: 2, organization_sequential_id: 0)
      end

      it "scopes the sequences to the billing entity" do
        invoice.save!
        invoice.finalized!

        expect(invoice).to be_valid
        expect(invoice.sequential_id).to eq(1)
        expect(invoice.billing_entity_sequential_id).to be_nil
        expect(invoice.organization_sequential_id).to be_zero
      end
    end

    context "when the same customer has invoices across multiple billing entities" do
      let(:billing_entity_2) { create(:billing_entity, organization:) }

      before do
        create(:invoice, customer:, organization:, billing_entity:, sequential_id: 1, billing_entity_sequential_id: 1, organization_sequential_id: 0)
        create(:invoice, customer:, organization:, billing_entity:, sequential_id: 2, billing_entity_sequential_id: 2, organization_sequential_id: 0)
        create(:invoice, customer:, organization:, billing_entity: billing_entity_2, sequential_id: 1, billing_entity_sequential_id: 1, organization_sequential_id: 0)
      end

      it "scopes sequential_id per (customer, billing_entity)" do
        invoice_in_entity_2 = build(
          :invoice,
          customer:,
          organization:,
          billing_entity: billing_entity_2,
          billing_entity_sequential_id: nil,
          organization_sequential_id: 0,
          status: :generating
        )
        invoice_in_entity_2.save!
        invoice_in_entity_2.finalized!

        invoice.save!
        invoice.finalized!

        expect(invoice_in_entity_2.sequential_id).to eq(2)
        expect(invoice.sequential_id).to eq(3)
      end
    end

    context "with invoices on other organization" do
      let(:other_organization) { create(:organization) }

      before do
        create(
          :invoice,
          organization: other_organization,
          customer: create(:customer, organization: other_organization),
          sequential_id: 1,
          organization_sequential_id: 0
        )
      end

      it "scopes the sequence to the organization" do
        invoice.save!
        invoice.finalized!

        expect(invoice).to be_valid
        expect(invoice.sequential_id).to eq(1)
        expect(invoice.organization_sequential_id).to be_zero
      end
    end

    context "with billing_entity numbering and invoices in another month" do
      let(:organization) { create(:organization, document_numbering: "per_organization") }
      let(:created_at) { Time.now.utc - 1.month }

      before do
        organization.default_billing_entity.update!(document_numbering: "per_billing_entity")
        create(:invoice, customer:, organization:, sequential_id: 1, billing_entity_sequential_id: 1, organization_sequential_id: 1, created_at:)
        create(:invoice, customer:, organization:, sequential_id: 2, billing_entity_sequential_id: 2, organization_sequential_id: 2, created_at:)
      end

      it "scopes the billing_entity_sequential_id to the billing_entity and month" do
        invoice.save!
        invoice.finalized!

        expect(invoice).to be_valid
        expect(invoice.sequential_id).to eq(3)
        expect(invoice.billing_entity_sequential_id).to eq(3)
        # expect(invoice.organization_sequential_id).to eq(3)
      end
    end

    context "when the invoice is a closed credit purchase" do
      let(:invoice) do
        create(:invoice, :credit_purchase, customer:, organization:, billing_entity:, billing_entity_sequential_id: nil, organization_sequential_id: 0, status: :closed)
      end

      it "assigns a sequential id when the invoice is finalized" do
        expect(invoice.sequential_id).to be_nil

        invoice.finalized!

        expect(invoice.sequential_id).to eq(1)
      end

      it "does not assign a sequential id while the invoice stays closed" do
        invoice.update!(payment_due_date: invoice.payment_due_date + 1.day)

        expect(invoice.reload.sequential_id).to be_nil
      end
    end
  end

  shared_context "with a contract fee" do
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:, invoice_type:) }
    let(:invoice_type) { :advance_charges }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }
    let(:contract_fee) do
      create(
        :fee,
        invoice:,
        subscription: nil,
        fee_type: :product,
        invoiceable: contract_rate_card.rate_card.product,
        contract:,
        contract_rate_card:,
        rate_card_rate:,
        organization:
      )
    end
  end

  describe ".product_catalog" do
    include_context "with a contract fee"

    context "when the invoice is a contract invoice without fees" do
      let(:invoice_type) { :contract }

      before { invoice }

      it { expect(described_class.product_catalog).to eq([invoice]) }
    end

    context "when the invoice is a credit purchase invoice" do
      let(:invoice_type) { :credit_purchase }

      before { invoice }

      it { expect(described_class.product_catalog).to eq([invoice]) }
    end

    context "when a contract invoice also holds a contract fee" do
      let(:invoice_type) { :contract }

      before { contract_fee }

      it "returns the invoice once" do
        expect(described_class.product_catalog).to eq([invoice])
      end
    end

    context "when an invoice of another type holds a contract fee" do
      before { contract_fee }

      it { expect(described_class.product_catalog).to eq([invoice]) }
    end

    context "when invoices have no contract fee" do
      before do
        invoice
        create(:invoice, customer:, organization:, invoice_type: :subscription)
      end

      it { expect(described_class.product_catalog).to be_empty }
    end

    context "when the contract fee is discarded" do
      before { contract_fee.discard! }

      it { expect(described_class.product_catalog).to be_empty }
    end

    it "looks up the fees of each invoice rather than every catalog fee" do
      expect(described_class.product_catalog.to_sql).to match(/EXISTS \(SELECT .+ FROM "fees" WHERE .*"fees"\."invoice_id" = "invoices"\."id"/)
    end
  end

  describe "#recurring?" do
    context "with a subscription invoice" do
      it "is false without a recurring subscription" do
        expect(invoice.recurring?).to be(false)
      end

      context "with a periodic invoice subscription" do
        before { create(:invoice_subscription, organization:, invoice:, recurring: true) }

        it { expect(invoice).to be_recurring }
      end
    end

    context "with a contract invoice" do
      let(:invoice) { create(:invoice, :draft, organization:, invoice_type: :contract) }
      let(:contract) { create(:contract, organization:, customer: invoice.customer) }

      it "is false without a scheduled operation" do
        expect(invoice.recurring?).to be(false)
      end

      context "with consolidated operations" do
        before do
          %i[contract_activation periodic_continuation].each do |reason|
            create(:billing_operation, organization:, invoice:, reason:, billing_at: invoice.created_at,
              contract_rate_card: create(:contract_rate_card, organization:, contract:))
          end
        end

        it "recognizes an on-time renewal alongside an activation" do
          expect(invoice).to be_recurring
        end
      end
    end
  end

  describe "#product_catalog?" do
    include_context "with a contract fee"

    context "when the invoice is a contract invoice" do
      let(:invoice_type) { :contract }

      it { expect(invoice).to be_product_catalog }
    end

    context "when the invoice is a credit purchase invoice" do
      let(:invoice_type) { :credit_purchase }

      it { expect(invoice).to be_product_catalog }

      context "when its fees are already loaded" do
        before { create(:credit_purchase_fee, invoice:, organization:) }

        it "reads its type without querying" do
          loaded_invoice = described_class.includes(:fees).find(invoice.id)

          expect(capture_sql { loaded_invoice.product_catalog? }).to be_empty
          expect(loaded_invoice).to be_product_catalog
        end
      end
    end

    context "when the invoice has a fee attached to a contract" do
      before { contract_fee }

      it { expect(invoice).to be_product_catalog }
    end

    context "when the invoice has no contract fee" do
      before { create(:fee, invoice:, organization:) }

      it { expect(invoice).not_to be_product_catalog }
    end

    context "when the fees are already loaded" do
      before { contract_fee }

      it "reads them without querying" do
        loaded_invoice = described_class.includes(:fees).find(invoice.id)

        expect(capture_sql { loaded_invoice.product_catalog? }).to be_empty
        expect(loaded_invoice).to be_product_catalog
      end
    end
  end

  describe "#regenerated_advance_charges?" do
    subject(:invoice) { build(:invoice, organization:, invoice_type:, voided_invoice_id:) }

    let(:voided_invoice_id) { SecureRandom.uuid }

    context "when the invoice is an advance_charges invoice regenerated from a voided one" do
      let(:invoice_type) { :advance_charges }

      it { expect(invoice.regenerated_advance_charges?).to be(true) }
    end

    context "when the invoice is an advance_charges invoice not regenerated" do
      let(:invoice_type) { :advance_charges }
      let(:voided_invoice_id) { nil }

      it { expect(invoice.regenerated_advance_charges?).to be(false) }
    end

    context "when the invoice is regenerated from a voided one of another type" do
      let(:invoice_type) { :subscription }

      it { expect(invoice.regenerated_advance_charges?).to be(false) }
    end
  end

  describe "#paid_advance_charges?" do
    subject(:invoice) { build(:invoice, organization:, invoice_type:, voided_invoice_id:) }

    let(:voided_invoice_id) { nil }

    context "when the invoice is an original advance_charges invoice" do
      let(:invoice_type) { :advance_charges }

      it { expect(invoice.paid_advance_charges?).to be(true) }
    end

    context "when the invoice is an advance_charges invoice regenerated from a voided one" do
      let(:invoice_type) { :advance_charges }
      let(:voided_invoice_id) { SecureRandom.uuid }

      it { expect(invoice.paid_advance_charges?).to be(false) }
    end

    context "when the invoice is of another type" do
      let(:invoice_type) { :subscription }

      it { expect(invoice.paid_advance_charges?).to be(false) }
    end
  end

  describe "ready_to_be_finalized" do
    let(:invoice) { create(:invoice, status: :draft, expected_finalization_date: Time.current - 1.day) }

    before { invoice }

    it "returns all invoices that are ready for finalization" do
      expect(described_class.ready_to_be_finalized.pluck(:id)).to include(invoice.id)
    end

    context "when expected_finalization_date has not been reached" do
      let(:invoice) { create(:invoice, status: :draft, expected_finalization_date: Time.current + 1.day) }

      it "returns all invoices that are ready for finalization" do
        expect(described_class.ready_to_be_finalized.pluck(:id)).not_to include(invoice.id)
      end
    end

    context "when expected_finalization_date is nil" do
      let(:invoice) { create(:invoice, status: :draft, issuing_date: Time.current + 1.day) }

      it "returns all invoices that are ready for finalization" do
        expect(described_class.ready_to_be_finalized.pluck(:id)).to include(invoice.id)
      end
    end
  end

  describe "ready_to_be_refreshed" do
    let(:invoices) do
      [
        create(:invoice, status: :draft, ready_to_be_refreshed: true),
        create(:invoice, status: :draft, ready_to_be_refreshed: false),
        create(:invoice, status: :finalized, ready_to_be_refreshed: true)
      ]
    end

    before { invoices }

    it "returns only the invoices that are ready for refresh" do
      expect(described_class.ready_to_be_refreshed.pluck(:id)).to include(invoices[0].id)
    end
  end

  describe ".with_active_contracts" do
    let(:customer) { create(:customer, organization:) }
    let(:active_invoice) { create(:invoice, organization:, customer:) }
    let(:pending_invoice) { create(:invoice, organization:, customer:) }
    let(:terminated_invoice) { create(:invoice, organization:, customer:) }

    before do
      active_contract = create(:contract, organization:, customer:)
      pending_contract = create(:contract, :pending, organization:, customer:)
      terminated_contract = create(:contract, :terminated, organization:, customer:)
      [
        [active_contract, active_invoice],
        [pending_contract, pending_invoice],
        [terminated_contract, terminated_invoice]
      ].each do |contract, invoice|
        contract_rate_card = create(:contract_rate_card, organization:, contract:)
        rate = create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
        create(:product_fee, invoice:, contract:, contract_rate_card:, rate_card_rate: rate, organization:)
      end
    end

    it "returns invoices related to active contracts" do
      expect(described_class.with_active_contracts).to eq([active_invoice])
    end
  end

  describe "when status is visible" do
    it do
      described_class::VISIBLE_STATUS.keys.each do |status|
        i = create(:invoice, status:)
        expect(i).to be_visible
        expect(i).not_to be_invisible
      end
    end
  end

  describe "when status is invisible" do
    it do
      described_class::INVISIBLE_STATUS.keys.each do |status|
        i = create(:invoice, status:)
        expect(i).to be_invisible
        expect(i).not_to be_visible
      end
    end
  end

  describe "#should_sync_invoice?" do
    subject(:method_call) { invoice.should_sync_invoice? }

    let(:invoice) { create(:invoice, customer:, organization:, status:) }

    context "when invoice is not finalized" do
      let(:status) { %i[draft generating voided].sample }

      context "without integration customer" do
        let(:customer) { create(:customer, organization:) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration customer" do
        let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }
        let(:integration) { create(:netsuite_integration, organization:, sync_invoices:) }
        let(:customer) { create(:customer, organization:) }

        before { integration_customer }

        context "when sync invoices is true" do
          let(:sync_invoices) { true }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when sync invoices is false" do
          let(:sync_invoices) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end
    end

    context "when invoice is finalized" do
      let(:status) { :finalized }

      context "without integration customer" do
        let(:customer) { create(:customer, organization:) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration customer" do
        let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }
        let(:integration) { create(:netsuite_integration, organization:, sync_invoices:) }
        let(:customer) { create(:customer, organization:) }

        before { integration_customer }

        context "when sync invoices is true" do
          let(:sync_invoices) { true }

          it "returns true" do
            expect(method_call).to eq(true)
          end

          context "with multi_connection" do
            let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

            it "returns false without an accounting snapshot" do
              expect(method_call).to eq(false)
            end

            context "when the invoice snapshotted the connection" do
              before do
                create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer:)
              end

              it "returns true" do
                expect(method_call).to eq(true)
              end
            end
          end
        end

        context "when sync invoices is false" do
          let(:sync_invoices) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when the invoice is self_billed" do
          let(:invoice) { create(:invoice, customer:, organization:, status:, self_billed: true) }
          let(:sync_invoices) { true }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "with a QuickBooks integration customer only" do
        let(:integration) { create(:quickbooks_integration, organization:, sync_invoices:) }
        let(:customer) { create(:customer, organization:) }

        before { create(:quickbooks_customer, integration:, customer:) }

        context "when sync invoices is true" do
          let(:sync_invoices) { true }

          it "returns true" do
            expect(method_call).to eq(true)
          end
        end

        context "when sync invoices is false" do
          let(:sync_invoices) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "with a non-accounting integration customer only" do
        let(:customer) { create(:customer, organization:) }

        before do
          create(:quickbooks_integration, organization:, sync_invoices: true)
          create(:hubspot_customer, integration: create(:hubspot_integration, organization:), customer:)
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
            integration: create(:netsuite_integration, organization:, sync_invoices: false))
        end
        let(:xero_customer) do
          create(:xero_customer, id: link_ids.first, customer:, is_default: false,
            integration: create(:xero_integration, organization:, sync_invoices: true))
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
            create(:invoice_connection, invoice: invoice, category: :accounting, payment_provider_customer: nil, integration_customer: xero_customer)

            expect(method_call).to eq(true)
          end

          it "returns false when the invoice snapshotted the link that does not sync" do
            create(:invoice_connection, invoice: invoice, category: :accounting, payment_provider_customer: nil, integration_customer: netsuite_customer)

            expect(method_call).to eq(false)
          end
        end
      end

      context "when the invoice skipped the accounting connection" do
        let(:customer) { create(:customer, organization:) }
        let(:integration) { create(:netsuite_integration, organization:, sync_invoices: true) }

        before do
          create(:netsuite_customer, integration:, customer:)
          create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: nil)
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

    context "when the invoice is finalized for a customer with an accounting integration" do
      include_context "with a contract fee"

      let(:invoice) { create(:invoice, customer:, organization:, invoice_type:, status: :finalized) }
      let(:integration) { create(:netsuite_integration, organization:, sync_invoices: true) }

      before { create(:netsuite_customer, integration:, customer:) }

      context "when the invoice is a contract invoice" do
        let(:invoice_type) { :contract }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "when the invoice holds a contract fee" do
        before { contract_fee }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "when the invoice has no contract fee" do
        it "returns true" do
          expect(method_call).to eq(true)
        end
      end
    end
  end

  describe "#accounting_integration_customer" do
    subject(:method_call) { invoice.accounting_integration_customer }

    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }
    let(:created_at) { Time.zone.now }
    let(:netsuite_customer) { create(:netsuite_customer, id: link_ids.last, customer:, created_at:) }
    let(:xero_customer) { create(:xero_customer, id: link_ids.first, customer:, is_default: false, created_at:) }

    context "without accounting connection" do
      before { create(:hubspot_customer, customer:) }

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "without multi_connection" do
      before do
        netsuite_customer
        xero_customer
        create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: nil)
      end

      it "returns the customer's first accounting connection, ignoring the default and the snapshot" do
        expect(method_call).to eq(xero_customer)
      end
    end

    context "with multi_connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

      context "without a snapshot" do
        before do
          netsuite_customer
          xero_customer
        end

        it "returns nil, ignoring the customer's accounting connections" do
          expect(method_call).to be_nil
        end
      end

      context "with a snapshot" do
        before do
          create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer:)
        end

        context "when the snapshot is a connection" do
          let(:integration_customer) { xero_customer }

          it "returns the snapshotted connection rather than the customer default" do
            expect(method_call).to eq(xero_customer)
          end
        end

        context "when the snapshot skipped the accounting connection" do
          let(:integration_customer) { nil }

          it "returns nil" do
            expect(method_call).to be_nil
          end
        end
      end
    end
  end

  describe "#should_sync_salesforce_invoice?" do
    subject(:method_call) { invoice.should_sync_salesforce_invoice? }

    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:invoice) { create(:invoice, customer:, organization:, status: :finalized) }
    let(:customer) { create(:customer, organization:) }

    context "with integration salesforce customer" do
      let(:integration_customer) { create(:salesforce_customer, integration:, customer:) }
      let(:integration) { create(:salesforce_integration, organization:) }

      before do
        create(:invoice_connection, invoice:, category: "crm", integration_customer:)
      end

      it "returns true" do
        expect(method_call).to eq(true)
      end

      context "when the invoice is self-billed" do
        let(:invoice) { create(:invoice, customer:, organization:, status: :finalized, self_billed: true) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end

    context "when the invoice skipped the CRM connection" do
      before do
        create(:salesforce_customer, customer:)
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: nil)
      end

      it "ignores the customer's salesforce connection" do
        expect(method_call).to eq(false)
      end
    end

    context "without a CRM snapshot" do
      before do
        create(:salesforce_customer, customer:)
      end

      it "ignores the customer's salesforce connection" do
        expect(method_call).to eq(false)
      end
    end

    context "without integration salesforce customer" do
      it "returns false" do
        expect(method_call).to eq(false)
      end
    end

    context "when multi_connection is disabled" do
      let(:organization) { create(:organization) }

      context "when the customer's default CRM connection is hubspot" do
        before do
          hubspot_customer = create(:hubspot_customer, customer:)
          create(:salesforce_customer, customer:, is_default: false)
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: hubspot_customer)
        end

        it "returns true" do
          expect(method_call).to eq(true)
        end
      end

      context "without integration salesforce customer" do
        before { create(:hubspot_customer, customer:) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end
  end

  describe "#should_sync_hubspot_invoice?" do
    subject(:method_call) { invoice.should_sync_hubspot_invoice? }

    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:invoice) { create(:invoice, customer:, organization:, status:) }
    let(:customer) { create(:customer, organization:) }

    context "when invoice is not finalized" do
      let(:status) { %i[draft generating voided].sample }

      context "without integration customer" do
        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration hubspot customer" do
        let(:integration_customer) { create(:hubspot_customer, integration:, customer:) }
        let(:integration) { create(:hubspot_integration, organization:, sync_invoices:) }

        before do
          create(:invoice_connection, invoice:, category: "crm", integration_customer:)
        end

        context "when sync invoices is true" do
          let(:sync_invoices) { true }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when sync invoices is false" do
          let(:sync_invoices) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when the snapshot is the salesforce connection" do
          let(:sync_invoices) { true }
          let(:integration_customer) { create(:salesforce_customer, customer:) }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "when the snapshot skipped the CRM connection" do
        before do
          create(:hubspot_customer, customer:, integration: create(:hubspot_integration, organization:, sync_invoices: true))
          create(:invoice_connection, invoice:, category: "crm", integration_customer: nil)
        end

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end

    context "when invoice is finalized" do
      let(:status) { :finalized }

      context "without integration customer" do
        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration hubspot customer" do
        let(:integration_customer) { create(:hubspot_customer, integration:, customer:) }
        let(:integration) { create(:hubspot_integration, organization:, sync_invoices:) }

        before do
          create(:invoice_connection, invoice:, category: "crm", integration_customer:)
        end

        context "when sync invoices is true" do
          let(:sync_invoices) { true }

          it "returns true" do
            expect(method_call).to eq(true)
          end
        end

        context "when sync invoices is false" do
          let(:sync_invoices) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when invoice is self_billed" do
          let(:invoice) { create(:invoice, customer:, organization:, status:, self_billed: true) }
          let(:sync_invoices) { true }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when the snapshot is the salesforce connection" do
          let(:integration_customer) { create(:salesforce_customer, customer:) }
          let(:sync_invoices) { true }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "when the snapshot skipped the CRM connection" do
        before do
          create(:hubspot_customer, customer:, integration: create(:hubspot_integration, organization:, sync_invoices: true))
          create(:invoice_connection, invoice:, category: "crm", integration_customer: nil)
        end

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end

    context "when a contract invoice is finalized for a customer with a Hubspot integration" do
      let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :contract, status: :finalized) }
      let(:integration) { create(:hubspot_integration, organization:, sync_invoices: true) }
      let(:integration_customer) { create(:hubspot_customer, integration:, customer:) }

      before do
        create(:invoice_connection, invoice:, category: "crm", integration_customer:)
      end

      it "returns true" do
        expect(method_call).to eq(true)
      end
    end

    context "when a finalized invoice has no CRM snapshot" do
      let(:status) { :finalized }

      before do
        create(:hubspot_customer, customer:, integration: create(:hubspot_integration, organization:, sync_invoices: true))
      end

      it "ignores the customer's hubspot connection" do
        expect(method_call).to eq(false)
      end
    end

    context "when multi_connection is disabled" do
      let(:organization) { create(:organization) }
      let(:status) { :finalized }
      let(:integration) { create(:hubspot_integration, organization:, sync_invoices: true) }

      context "when the customer's default CRM connection is salesforce" do
        before do
          create(:hubspot_customer, integration:, customer:, is_default: false)
          salesforce_customer = create(:salesforce_customer, customer:)
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: salesforce_customer)
        end

        it "returns true" do
          expect(method_call).to eq(true)
        end
      end

      context "without integration hubspot customer" do
        before { create(:salesforce_customer, customer:) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end
  end

  describe "#should_update_hubspot_invoice?" do
    subject(:method_call) { invoice.should_update_hubspot_invoice? }

    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:invoice) { create(:invoice, customer:, organization:, status:) }
    let(:customer) { create(:customer, organization:) }

    context "when invoice is not finalized" do
      let(:status) { %i[draft generating voided].sample }

      context "without integration customer" do
        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration hubpot customer" do
        let(:integration_customer) { create(:hubspot_customer, integration:, customer:) }
        let(:integration) { create(:hubspot_integration, organization:, sync_invoices:) }

        before do
          create(:invoice_connection, invoice:, category: "crm", integration_customer:)
        end

        context "when sync invoices is true" do
          let(:sync_invoices) { true }

          it "returns true" do
            expect(method_call).to eq(true)
          end

          context "when invoice is self_billed" do
            let(:invoice) { create(:invoice, customer:, organization:, status:, self_billed: true) }

            it "returns false" do
              expect(method_call).to eq(false)
            end
          end
        end

        context "when sync invoices is false" do
          let(:sync_invoices) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when the snapshot is the salesforce connection" do
          let(:sync_invoices) { true }
          let(:integration_customer) { create(:salesforce_customer, customer:) }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "when the snapshot skipped the CRM connection" do
        before do
          create(:hubspot_customer, customer:, integration: create(:hubspot_integration, organization:, sync_invoices: true))
          create(:invoice_connection, invoice:, category: "crm", integration_customer: nil)
        end

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end

    context "when invoice is finalized" do
      let(:status) { :finalized }

      context "without integration customer" do
        it "returns false" do
          expect(method_call).to eq(false)
        end
      end

      context "with integration hubspot customer" do
        let(:integration_customer) { create(:hubspot_customer, integration:, customer:) }
        let(:integration) { create(:hubspot_integration, organization:, sync_invoices:) }

        before do
          create(:invoice_connection, invoice:, category: "crm", integration_customer:)
        end

        context "when sync invoices is true" do
          let(:sync_invoices) { true }

          it "returns true" do
            expect(method_call).to eq(true)
          end

          context "when invoice is self_billed" do
            let(:invoice) { create(:invoice, customer:, organization:, status:, self_billed: true) }

            it "returns false" do
              expect(method_call).to eq(false)
            end
          end
        end

        context "when sync invoices is false" do
          let(:sync_invoices) { false }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end

        context "when the snapshot is the salesforce connection" do
          let(:sync_invoices) { true }
          let(:integration_customer) { create(:salesforce_customer, customer:) }

          it "returns false" do
            expect(method_call).to eq(false)
          end
        end
      end

      context "when the snapshot skipped the CRM connection" do
        before do
          create(:hubspot_customer, customer:, integration: create(:hubspot_integration, organization:, sync_invoices: true))
          create(:invoice_connection, invoice:, category: "crm", integration_customer: nil)
        end

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end

    context "when a finalized invoice has no CRM snapshot" do
      let(:status) { :finalized }

      before do
        create(:hubspot_customer, customer:, integration: create(:hubspot_integration, organization:, sync_invoices: true))
      end

      it "ignores the customer's hubspot connection" do
        expect(method_call).to eq(false)
      end
    end

    context "when multi_connection is disabled" do
      let(:organization) { create(:organization) }
      let(:status) { :finalized }
      let(:integration) { create(:hubspot_integration, organization:, sync_invoices: true) }

      context "when the customer's default CRM connection is salesforce" do
        before do
          create(:hubspot_customer, integration:, customer:, is_default: false)
          salesforce_customer = create(:salesforce_customer, customer:)
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: salesforce_customer)
        end

        it "returns true" do
          expect(method_call).to eq(true)
        end
      end

      context "without integration hubspot customer" do
        before { create(:salesforce_customer, customer:) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end
  end

  describe "#hubspot_integration_customer" do
    subject(:method_call) { invoice.hubspot_integration_customer }

    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:hubspot_customer) { create(:hubspot_customer, customer:) }
    let(:salesforce_customer) { create(:salesforce_customer, customer:, is_default: false) }

    before { hubspot_customer }

    context "without a CRM snapshot" do
      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "with a CRM snapshot of the hubspot connection" do
      before do
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: hubspot_customer)
      end

      it "returns the snapshotted connection" do
        expect(method_call).to eq(hubspot_customer)
      end
    end

    context "with a CRM snapshot of a salesforce connection" do
      before do
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: salesforce_customer)
      end

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "with a skipped CRM snapshot" do
      before do
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: nil)
      end

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "when multi_connection is disabled" do
      let(:organization) { create(:organization) }
      let(:hubspot_customer) { create(:hubspot_customer, customer:, is_default: false) }
      let(:salesforce_customer) { create(:salesforce_customer, customer:) }

      before { salesforce_customer }

      it "returns the customer's hubspot connection" do
        expect(method_call).to eq(hubspot_customer)
      end

      context "with a CRM snapshot of a salesforce connection" do
        before do
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: salesforce_customer)
        end

        it "returns the customer's hubspot connection" do
          expect(method_call).to eq(hubspot_customer)
        end
      end

      context "with a skipped CRM snapshot" do
        before do
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: nil)
        end

        it "returns the customer's hubspot connection" do
          expect(method_call).to eq(hubspot_customer)
        end
      end

      context "without a hubspot connection" do
        let(:hubspot_customer) { nil }

        it "returns nil" do
          expect(method_call).to be_nil
        end
      end
    end
  end

  describe "#salesforce_integration_customer" do
    subject(:method_call) { invoice.salesforce_integration_customer }

    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:salesforce_customer) { create(:salesforce_customer, customer:) }
    let(:hubspot_customer) { create(:hubspot_customer, customer:, is_default: false) }

    before { salesforce_customer }

    context "without a CRM snapshot" do
      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "with a CRM snapshot of a salesforce connection" do
      before do
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: salesforce_customer)
      end

      it "returns the snapshotted connection" do
        expect(method_call).to eq(salesforce_customer)
      end
    end

    context "with a CRM snapshot of a hubspot connection" do
      before do
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: hubspot_customer)
      end

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "with a skipped CRM snapshot" do
      before do
        create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: nil)
      end

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "when multi_connection is disabled" do
      let(:organization) { create(:organization) }
      let(:salesforce_customer) { create(:salesforce_customer, customer:, is_default: false) }
      let(:hubspot_customer) { create(:hubspot_customer, customer:) }

      before { hubspot_customer }

      it "returns the customer's salesforce connection" do
        expect(method_call).to eq(salesforce_customer)
      end

      context "with a CRM snapshot of a hubspot connection" do
        before do
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: hubspot_customer)
        end

        it "returns the customer's salesforce connection" do
          expect(method_call).to eq(salesforce_customer)
        end
      end

      context "with a skipped CRM snapshot" do
        before do
          create(:invoice_connection, invoice:, category: :crm, payment_provider_customer: nil, integration_customer: nil)
        end

        it "returns the customer's salesforce connection" do
          expect(method_call).to eq(salesforce_customer)
        end
      end

      context "without a salesforce connection" do
        let(:salesforce_customer) { nil }

        it "returns nil" do
          expect(method_call).to be_nil
        end
      end
    end
  end

  describe "#should_deliver_finalized_email?" do
    subject(:method_call) { invoice.should_deliver_finalized_email? }

    let(:invoice) { create(:invoice, organization:, billing_entity:) }
    let(:billing_entity) { create(:billing_entity, organization:, email_settings: ["invoice.finalized"]) }

    it "returns false without a premium license" do
      expect(method_call).to eq(false)
    end

    context "with a premium license", :premium do
      it "returns true when the billing entity emails finalized invoices" do
        expect(method_call).to eq(true)
      end

      context "when the billing entity does not email finalized invoices" do
        # The organization and the billing entity of the customer keep the setting (factory default).
        let(:billing_entity) { create(:billing_entity, organization:, email_settings: ["credit_note.created"]) }

        it "returns false" do
          expect(method_call).to eq(false)
        end
      end
    end
  end

  describe "payment connection" do
    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_us") }
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:stripe_us) { create(:stripe_provider, organization:, code: "stripe_us") }
    let(:gocardless) { create(:gocardless_provider, organization:, code: "gocardless_eu") }
    let(:stripe_us_customer) { create(:stripe_customer, customer:, payment_provider: stripe_us) }
    let(:gocardless_customer) { create(:gocardless_customer, customer:, payment_provider: gocardless) }

    before do
      stripe_us_customer
      gocardless_customer
    end

    context "without a snapshot" do
      it "returns nothing when the customer has no default connection" do
        expect(invoice.payment_provider_customer).to be_nil
        expect(invoice.payment_provider).to be_nil
        expect(invoice.payment_provider_type).to be_nil
        expect(invoice.payment_provider_code).to be_nil
      end

      context "when the customer has a default connection" do
        let(:gocardless_customer) { create(:gocardless_customer, customer:, payment_provider: gocardless, is_default: true) }

        it "returns the customer's default connection rather than the customer's provider" do
          expect(invoice.payment_provider_customer).to eq(gocardless_customer)
          expect(invoice.payment_provider).to eq(gocardless)
          expect(invoice.payment_provider_type).to eq("gocardless")
          expect(invoice.payment_provider_code).to eq("gocardless_eu")
        end
      end

      context "when multi_connection is disabled" do
        let(:organization) { create(:organization) }

        it "returns the connection of the customer's payment provider" do
          expect(invoice.payment_provider_customer).to eq(stripe_us_customer)
          expect(invoice.payment_provider).to eq(stripe_us)
          expect(invoice.payment_provider_type).to eq("stripe")
          expect(invoice.payment_provider_code).to eq("stripe_us")
        end

        context "when the customer has no payment provider type and the organization has a single provider" do
          let(:customer) { create(:customer, organization:, payment_provider: nil, payment_provider_code: nil) }
          let(:gocardless_customer) { nil }

          it "returns the connection of that provider but no type nor code" do
            expect(invoice.payment_provider_customer).to eq(stripe_us_customer)
            expect(invoice.payment_provider).to eq(stripe_us)
            expect(invoice.payment_provider_type).to be_nil
            expect(invoice.payment_provider_code).to be_nil
          end
        end
      end
    end

    context "with a snapshot" do
      before do
        create(:invoice_connection, invoice:, category: :payment, payment_provider_customer:)
      end

      context "when the snapshot is a connection" do
        let(:payment_provider_customer) { gocardless_customer }

        it "returns the snapshotted connection rather than the customer's provider" do
          expect(invoice.payment_provider_customer).to eq(gocardless_customer)
          expect(invoice.payment_provider).to eq(gocardless)
          expect(invoice.payment_provider_type).to eq("gocardless")
          expect(invoice.payment_provider_code).to eq("gocardless_eu")
        end

        context "when multi_connection is disabled" do
          let(:organization) { create(:organization) }

          it "ignores the snapshot and returns the connection of the customer's payment provider" do
            expect(invoice.payment_provider_customer).to eq(stripe_us_customer)
            expect(invoice.payment_provider).to eq(stripe_us)
            expect(invoice.payment_provider_type).to eq("stripe")
            expect(invoice.payment_provider_code).to eq("stripe_us")
          end
        end
      end

      context "when the snapshot skipped the payment connection" do
        let(:payment_provider_customer) { nil }

        it "returns nothing" do
          expect(invoice.payment_provider_customer).to be_nil
          expect(invoice.payment_provider).to be_nil
          expect(invoice.payment_provider_type).to be_nil
          expect(invoice.payment_provider_code).to be_nil
        end

        context "when multi_connection is disabled" do
          let(:organization) { create(:organization) }

          it "returns the connection of the customer's payment provider" do
            expect(invoice.payment_provider_customer).to eq(stripe_us_customer)
            expect(invoice.payment_provider).to eq(stripe_us)
            expect(invoice.payment_provider_type).to eq("stripe")
            expect(invoice.payment_provider_code).to eq("stripe_us")
          end
        end
      end

      context "when the snapshot is the manual connection" do
        let(:payment_provider_customer) { create(:manual_payment_provider_customer, customer:) }

        it "returns the manual connection with no provider" do
          expect(invoice.payment_provider_customer).to eq(payment_provider_customer)
          expect(invoice.payment_provider).to be_nil
          expect(invoice.payment_provider_type).to be_nil
          expect(invoice.payment_provider_code).to be_nil
        end
      end

      context "when the snapshotted connection was removed since" do
        let(:payment_provider_customer) { gocardless_customer }

        before { gocardless_customer.discard! }

        it "does not fall back to the customer's provider" do
          expect(invoice.reload.payment_provider_customer).to be_nil
          expect(invoice.payment_provider).to be_nil
          expect(invoice.payment_provider_type).to be_nil
          expect(invoice.payment_provider_code).to be_nil
rbenv: version `4.0.10' is not installed (set by /Users/vankiru/projects/evil/getlago/lago/api/.ruby-version)
        invoice.update!(payment_due_date: invoice.payment_due_date + 1.day)

        expect(invoice.reload.number).to eq("LAG-#{billing_entity_id_substring}-DRAFT")
      end
    end

    context "with billing entity numbering" do
      let(:billing_entity) { create(:billing_entity, organization:, name: "lago", document_numbering: "per_billing_entity") }

      it "scopes the billing_entity_sequential_id to the billing entity and month" do
        invoice.save!
        invoice.finalized!
        billing_entity_id_substring = billing_entity.id.last(4).upcase

        expect(invoice.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-001")
      end

      context "when the invoice is a closed credit purchase" do
        let(:invoice) { create(:invoice, :credit_purchase, customer:, organization:, billing_entity:, billing_entity_sequential_id: nil, status: :closed) }
        let(:billing_entity_id_substring) { billing_entity.id.last(4).upcase }

        it "assigns a billing entity number when the invoice is finalized" do
          expect(invoice.number).to eq("LAG-#{billing_entity_id_substring}-DRAFT")

          invoice.finalized!

          expect(invoice).to have_attributes(
            number: "LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-001",
            sequential_id: 1,
            billing_entity_sequential_id: 1
          )
        end

        it "keeps the draft number while the invoice stays closed" do
          invoice.update!(payment_due_date: invoice.payment_due_date + 1.day)

          expect(invoice.reload).to have_attributes(
            number: "LAG-#{billing_entity_id_substring}-DRAFT",
            sequential_id: nil,
            billing_entity_sequential_id: nil
          )
        end
      end

      context "with existing invoices in current month" do
        let(:created_at) { Time.now.utc }

        before do
          create(:invoice, customer:, billing_entity:, organization:, sequential_id: 4, billing_entity_sequential_id: 14, created_at:)
          create(:invoice, customer:, billing_entity:, organization:, sequential_id: 5, billing_entity_sequential_id: 15, created_at:)
        end

        it "scopes the billing_entity_sequential_id to the billing entity and month" do
          invoice.save!
          invoice.finalized!

          billing_entity_id_substring = billing_entity.id.last(4).upcase

          expect(invoice.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-016")
        end

        context "when invoice is self_billed" do
          let(:invoice) { build(:invoice, customer:, organization:, billing_entity:, billing_entity_sequential_id: nil, status: :generating, self_billed: true) }

          it "generates the invoice number based on customer sequence" do
            invoice.customer.update(sequential_id: 27)
            invoice.save!
            invoice.finalized!
            billing_entity_id_substring = billing_entity.id.last(4).upcase

            expect(invoice.number).to eq("LAG-#{billing_entity_id_substring}-027-006")
          end
        end
      end

      context "with existing invoices in previous month" do
        let(:created_at) { Time.now.utc - 1.month }

        before do
          create(:invoice, customer:, billing_entity:, organization:, sequential_id: 4, billing_entity_sequential_id: 14, created_at:)
          create(:invoice, customer:, billing_entity:, organization:, sequential_id: 5, billing_entity_sequential_id: 15, created_at:)
        end

        it "scopes the billing_entity_sequential_id to the billing entity and month" do
          invoice.save!
          invoice.finalized!

          billing_entity_id_substring = billing_entity.id.last(4).upcase

          expect(invoice.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-016")
        end
      end

      context "with existing draft invoices that have generated sequential ids" do
        let(:created_at) { Time.now.utc }

        let(:invoice1) do
          create(
            :invoice,
            customer:,
            organization:,
            billing_entity:,
            sequential_id: 4,
            billing_entity_sequential_id: 14,
            created_at:,
            status: :draft,
            number: "LAG-#{billing_entity.id.last(4).upcase}-#{Time.now.utc.strftime("%Y%m")}-014"
          )
        end
        let(:invoice2) do
          create(
            :invoice,
            customer:,
            organization:,
            billing_entity:,
            sequential_id: 5,
            billing_entity_sequential_id: 15,
            created_at:,
            number: "LAG-#{billing_entity.id.last(4).upcase}-#{Time.now.utc.strftime("%Y%m")}-015"
          )
        end

        before do
          invoice1
          invoice2
        end

        it "scopes the billing_entity_sequential_id to the billing entity and month" do
          invoice.save!
          invoice.finalized!

          billing_entity_id_substring = billing_entity.id.last(4).upcase

          expect(invoice.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-016")

          invoice1.update!(payment_due_date: invoice1.payment_due_date + 1.day)
          invoice2.update!(payment_due_date: invoice2.payment_due_date + 1.day)

          expect(invoice1.reload.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-014")
          expect(invoice2.reload.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-015")

          invoice1.finalized!

          expect(invoice1.reload.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-014")
        end
      end

      context "with existing draft invoices that does not have generated sequential ids" do
        let(:created_at) { Time.now.utc }

        let(:invoice1) do
          create(
            :invoice,
            customer:,
            organization:,
            billing_entity:,
            sequential_id: nil,
            billing_entity_sequential_id: nil,
            created_at:,
            status: :draft,
            number: "LAG-#{billing_entity.id.last(4).upcase}-DRAFT"
          )
        end
        let(:invoice2) do
          create(
            :invoice,
            customer:,
            organization:,
            billing_entity:,
            sequential_id: 4,
            billing_entity_sequential_id: 14,
            created_at:,
            number: "LAG-#{billing_entity.id.last(4).upcase}-#{Time.now.utc.strftime("%Y%m")}-014"
          )
        end

        before do
          invoice1
          invoice2
        end

        it "scopes the billing_entity_sequential_id to the billing entity and month" do
          invoice.save!
          invoice.finalized!

          billing_entity_id_substring = billing_entity.id.last(4).upcase

          expect(invoice.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-015")

          invoice1.update!(payment_due_date: invoice1.payment_due_date + 1.day)
          invoice2.update!(payment_due_date: invoice2.payment_due_date + 1.day)

          expect(invoice1.reload.number).to eq("LAG-#{billing_entity_id_substring}-DRAFT")
          expect(invoice2.reload.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-014")

          invoice1.finalized!

          expect(invoice1.reload.number).to eq("LAG-#{billing_entity_id_substring}-#{Time.now.utc.strftime("%Y%m")}-016")
        end
      end
    end
  end

  describe "#currency" do
    let(:invoice) { build(:invoice, currency: "JPY") }

    it { expect(invoice.currency).to eq("JPY") }
  end

  describe "monetized amounts" do
    let(:invoice) do
      build(
        :invoice,
        currency: "EUR",
        coupons_amount_cents: 1,
        credit_notes_amount_cents: 2,
        fees_amount_cents: 3,
        prepaid_credit_amount_cents: 4,
        progressive_billing_credit_amount_cents: 5,
        sub_total_excluding_taxes_amount_cents: 6,
        sub_total_including_taxes_amount_cents: 7,
        total_amount_cents: 8,
        total_paid_amount_cents: 9,
        taxes_amount_cents: 10
      )
    end

    it "returns each amount as money in the invoice currency" do
      expect(invoice.coupons_amount).to eq(Money.new(1, "EUR"))
      expect(invoice.credit_notes_amount).to eq(Money.new(2, "EUR"))
      expect(invoice.fees_amount).to eq(Money.new(3, "EUR"))
      expect(invoice.prepaid_credit_amount).to eq(Money.new(4, "EUR"))
      expect(invoice.progressive_billing_credit_amount).to eq(Money.new(5, "EUR"))
      expect(invoice.sub_total_excluding_taxes_amount).to eq(Money.new(6, "EUR"))
      expect(invoice.sub_total_including_taxes_amount).to eq(Money.new(7, "EUR"))
      expect(invoice.total_amount).to eq(Money.new(8, "EUR"))
      expect(invoice.total_paid_amount).to eq(Money.new(9, "EUR"))
      expect(invoice.taxes_amount).to eq(Money.new(10, "EUR"))
    end
  end

  describe "#prepaid_granted_credit_amount" do
    let(:invoice) { build(:invoice, currency: "USD", prepaid_granted_credit_amount_cents: 500) }

    it "returns the granted credit amount as Money" do
      expect(invoice.prepaid_granted_credit_amount).to eq(Money.new(500, "USD"))
    end

    context "when nil" do
      let(:invoice) { build(:invoice, currency: "USD", prepaid_granted_credit_amount_cents: nil) }

      it { expect(invoice.prepaid_granted_credit_amount).to be_nil }
    end
  end

  describe "#prepaid_purchased_credit_amount" do
    let(:invoice) { build(:invoice, currency: "USD", prepaid_purchased_credit_amount_cents: 300) }

    it "returns the purchased credit amount as Money" do
      expect(invoice.prepaid_purchased_credit_amount).to eq(Money.new(300, "USD"))
    end

    context "when nil" do
      let(:invoice) { build(:invoice, currency: "USD", prepaid_purchased_credit_amount_cents: nil) }

      it { expect(invoice.prepaid_purchased_credit_amount).to be_nil }
    end
  end

  describe "#charge_amount" do
    let(:organization) { create(:organization, name: "LAGO") }
    let(:customer) { create(:customer, organization:) }
    let(:subscription) { create(:subscription, organization:, customer:) }
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:fees) { create_list(:fee, 3, invoice:) }

    it "returns the charges amount" do
      expect(invoice.charge_amount.to_s).to eq("0.00")
    end
  end

  describe "#preload_contract_fee_taxes" do
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, customer: invoice.customer, catalog_plan:) }
    let(:contract_tax) { create(:tax, organization:, rate: 20) }

    before do
      create(:plan_applied_tax, organization:, plan: nil, catalog_plan:, tax: create(:tax, organization:, rate: 10))
      create(:contract_applied_tax, contract:, tax: contract_tax)
      2.times do
        contract_rate_card = create(:contract_rate_card, organization:, contract:)
        rate_card_rate = create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
        create(:product_fee, invoice:, contract:, contract_rate_card:, rate_card_rate:, organization:, amount_cents: 1_000, precise_amount_cents: 1_000)
      end
    end

    it "loads each fee's contract taxes, which taxing the fees then reads without a query" do
      loaded = described_class.find(invoice.id)
      loaded.preload_contract_fee_taxes

      queries = capture_sql { loaded.fees.each { Fees::ApplyTaxesService.call!(fee: it, customer: loaded.customer) } }

      expect(loaded.fees.map { it.applied_taxes.map(&:tax_code) }).to eq([[contract_tax.code]] * 2)
      expect(queries.grep(/"(?:contracts_taxes|plans_taxes)"/)).to be_empty
    end
  end

  describe "#fee_total_amount_cents" do
    let(:organization) { create(:organization, name: "LAGO") }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:, fees_amount_cents: 233, coupons_amount_cents:, taxes_amount_cents:) }
    let(:coupons_amount_cents) { 0 }
    let(:taxes_amount_cents) { 47 }

    before do
      create(:fee, invoice:, amount_cents: 100, taxes_rate: 20)
      create(:fee, invoice:, amount_cents: 133, taxes_rate: 20)
    end

    it "returns the fee amount vat included" do
      expect(invoice.fee_total_amount_cents).to eq(233 + 47)
    end

    context "with a coupon" do
      let(:coupons_amount_cents) { 33 }
      let(:taxes_amount_cents) { 40 }

      it "adds the tax computed after the coupon" do
        expect(invoice.fee_total_amount_cents).to eq(233 + 40)
      end
    end

    context "with provider taxes booked above the rate" do
      let(:taxes_amount_cents) { 50 }

      it "adds the booked tax" do
        expect(invoice.fee_total_amount_cents).to eq(233 + 50)
      end
    end
  end

  describe "#booked_tax_by_fee_tax" do
    subject(:booked_tax) { invoice.booked_tax_by_fee_tax }

    let(:invoice) { create(:invoice, taxes_amount_cents:) }
    let(:taxes_amount_cents) { 2 }
    let(:fees) do
      Array.new(4) { |index| create(:fee, invoice:, amount_cents: [6, 3, 3, 3][index], created_at: index.minutes.from_now) }
    end
    let(:booked_cents) { [0, 0, 1, 1] }
    let(:exact_cents) { [0.6, 0.3, 0.3, 0.3] }
    let(:invoice_taxes) { [create(:invoice_applied_tax, invoice:, tax: nil, taxable_base_amount_cents: 100, tax_code: "sales", tax_rate: 10, amount_cents: taxes_amount_cents)] }
    let(:fee_taxes) do
      fees.each_with_index.map do |fee, index|
        create(:fee_applied_tax, fee:, tax: nil, tax_code: "sales", tax_rate: 10, amount_cents: booked_cents[index], precise_amount_cents: exact_cents[index])
      end
    end

    before do
      invoice_taxes
      fee_taxes
    end

    it "returns the booked rows when they add up to their invoice tax" do
      expect(booked_tax).to eq(fee_taxes.zip([0, 0, 1, 1]).to_h)
      expect(invoice.booked_tax_by_fee).to eq(fees.zip([0, 0, 1, 1]).to_h)
    end

    context "when the booked rows do not add up to their invoice tax" do
      let(:booked_cents) { [1, 0, 0, 0] }

      it "splits the invoice tax by the exact row amounts" do
        expect(booked_tax).to eq(fee_taxes.zip([1, 1, 0, 0]).to_h)
        expect(invoice.booked_tax_by_fee).to eq(fees.zip([1, 1, 0, 0]).to_h)
      end
    end

    context "when every row was booked without an exact amount" do
      let(:taxes_amount_cents) { 3 }
      let(:booked_cents) { [1, 1, 0, 0] }
      let(:exact_cents) { [0, 0, 0, 0] }

      it "splits the invoice tax by the booked row amounts" do
        expect(booked_tax).to eq(fee_taxes.zip([2, 1, 0, 0]).to_h)
      end
    end

    context "with several invoice taxes" do
      let(:fees) { Array.new(2) { |index| create(:fee, invoice:, created_at: index.minutes.from_now) } }
      let(:invoice_tax_cents) { {"state" => 1, "county" => 1} }
      let(:invoice_taxes) do
        invoice_tax_cents.map do |tax_code, amount_cents|
          create(:invoice_applied_tax, invoice:, tax: nil, taxable_base_amount_cents: 100, tax_code:, tax_rate: tax_rates.fetch(tax_code), amount_cents:)
        end
      end
      let(:tax_rates) { {"state" => 15, "county" => 10} }
      let(:row_cents) { {"state" => [1, 0.6], "county" => [0, 0.4]} }
      let(:fee_taxes) do
        row_cents.to_h do |tax_code, (amount_cents, precise_amount_cents)|
          rows = fees.map do |fee|
            create(:fee_applied_tax, fee:, tax: nil, tax_code:, tax_rate: tax_rates.fetch(tax_code), amount_cents:, precise_amount_cents:)
          end
          [tax_code, rows]
        end
      end

      context "when the rows add up in total but not per invoice tax" do
        it "keeps what each invoice tax charged" do
          expect(booked_tax.values_at(*fee_taxes["state"])).to eq([1, 0])
          expect(booked_tax.values_at(*fee_taxes["county"])).to eq([1, 0])
          expect(invoice.booked_tax_by_fee).to eq(fees.first => 2, fees.last => 0)
        end
      end

      context "when the invoice taxes do not add up to the invoice tax" do
        let(:taxes_amount_cents) { 3 }
        let(:row_cents) { {"state" => [1, 1.2], "county" => [1, 0.6]} }

        it "splits the invoice tax across invoice taxes by exact amounts" do
          expect(booked_tax.values_at(*fee_taxes["state"])).to eq([1, 1])
          expect(booked_tax.values_at(*fee_taxes["county"])).to eq([1, 0])
        end
      end
    end

    context "when a fee has several rows" do
      let(:taxes_amount_cents) { 4 }
      let(:fees) { Array.new(2) { |index| create(:fee, invoice:, created_at: index.minutes.from_now) } }
      let(:tax_codes) { %w[state county city district] }
      let(:invoice_taxes) do
        tax_codes.map { |tax_code| create(:invoice_applied_tax, invoice:, tax: nil, taxable_base_amount_cents: 100, tax_code:, tax_rate: 12.5, amount_cents: 1) }
      end
      let(:fee_taxes) do
        tax_codes.flat_map do |tax_code|
          fees.map { |fee| create(:fee_applied_tax, fee:, tax: nil, tax_code:, tax_rate: 12.5, amount_cents: 1, precise_amount_cents: 0.5) }
        end
      end

      it "sums each fee's rows from the same split" do
        expect(invoice.booked_tax_by_fee_tax.values).to eq([1, 1, 1, 1, 0, 0, 0, 0])
        expect(invoice.booked_tax_by_fee).to eq(fees.first => 4, fees.last => 0)
      end
    end

    context "when a fee has no tax rows" do
      let(:taxes_amount_cents) { 3 }
      let(:invoice_taxes) { [create(:invoice_applied_tax, invoice:, tax: nil, taxable_base_amount_cents: 100, tax_code: "sales", tax_rate: 10, amount_cents: 1)] }
      let(:fees) { [create(:fee, invoice:), create(:fee, invoice:, taxes_amount_cents: 1, taxes_precise_amount_cents: 1.6)] }
      let(:fee_taxes) do
        [create(:fee_applied_tax, fee: fees.first, tax: nil, tax_code: "sales", tax_rate: 10, amount_cents: 1, precise_amount_cents: 1.4)]
      end

      it "books the fee's own tax as one unit" do
        expect(booked_tax).to eq(fee_taxes.first => 1, fees.last => 2)
        expect(invoice.booked_tax_by_fee).to eq(fees.first => 1, fees.last => 2)
      end
    end

    context "when a row matches no invoice tax" do
      let(:taxes_amount_cents) { 3 }
      let(:invoice_taxes) { [create(:invoice_applied_tax, invoice:, tax: nil, taxable_base_amount_cents: 100, tax_code: "sales", tax_rate: 10, amount_cents: 1)] }
      let(:fees) { Array.new(2) { |index| create(:fee, invoice:, created_at: index.minutes.from_now) } }
      let(:fee_taxes) do
        [
          create(:fee_applied_tax, fee: fees.first, tax: nil, tax_code: "sales", tax_rate: 10, amount_cents: 1, precise_amount_cents: 1.2),
          create(:fee_applied_tax, fee: fees.last, tax: nil, tax_code: "city", tax_rate: 5, amount_cents: 1, precise_amount_cents: 1.8)
        ]
      end

      it "splits the invoice tax with the matched invoice taxes" do
        expect(booked_tax).to eq(fee_taxes.first => 1, fee_taxes.last => 2)
      end
    end

    context "when the rows carry no amount at all" do
      let(:booked_cents) { [0, 0, 0, 0] }
      let(:exact_cents) { [0, 0, 0, 0] }

      it "still books the invoice tax on the first rows" do
        expect(booked_tax).to eq(fee_taxes.zip([1, 1, 0, 0]).to_h)
      end
    end

    context "when the invoice taxes are native" do
      let(:invoice_taxes) { [create(:invoice_applied_tax, invoice:, tax_code: "sales", tax_rate: 10, amount_cents: taxes_amount_cents)] }
      let(:fees) do
        Array.new(4) { |index| create(:fee, invoice:, taxes_amount_cents: [1, 0, 0, 1][index], created_at: index.minutes.from_now) }
      end

      it "books each fee's own tax" do
        expect(invoice.booked_tax_by_fee).to eq(fees.zip([1, 0, 0, 1]).to_h)
      end
    end

    context "when the invoice is not saved" do
      let(:invoice) { build(:invoice, taxes_amount_cents: 1) }
      let(:invoice_taxes) { [build(:invoice_applied_tax, invoice:, tax: nil, taxable_base_amount_cents: 100, tax_code: "sales", tax_rate: 10, amount_cents: 1)] }
      let(:fees) { Array.new(2) { build(:fee, invoice:) } }
      let(:fee_taxes) do
        fees.map do |fee|
          build(:fee_applied_tax, fee:, tax: nil, tax_code: "sales", tax_rate: 10, amount_cents: 1, precise_amount_cents: 0.5)
            .tap { |fee_tax| fee.applied_taxes << fee_tax }
        end
      end

      before do
        invoice.fees = fees
        invoice.applied_taxes = invoice_taxes
      end

      it "keys the split by record" do
        expect(booked_tax).to eq(fee_taxes.first => 1, fee_taxes.last => 0)
        expect(invoice.booked_tax_by_fee).to eq(fees.first => 1, fees.last => 0)
      end
    end
  end

  describe "#subscription_amount" do
    let(:organization) { create(:organization, name: "LAGO") }
    let(:customer) { create(:customer, organization:) }
    let(:subscription) { create(:subscription, organization:, customer:) }
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:fees) { create_list(:fee, 2, invoice:) }

    it "returns the subscriptions amount" do
      create(:fee, invoice:, amount_cents: 200)
      create(:fee, invoice:, amount_cents: 100)
      create(:charge_fee, invoice:, charge_id: create(:standard_charge).id)

      expect(invoice.subscription_amount.to_s).to eq("3.00")
    end
  end

  describe "#invoice_subscription" do
    let(:invoice_subscription) { create(:invoice_subscription) }

    it "returns the invoice_subscription for the given subscription id" do
      invoice = invoice_subscription.invoice
      subscription = invoice_subscription.subscription

      expect(invoice.invoice_subscription(subscription.id)).to eq(invoice_subscription)
    end
  end

  describe "#has_different_boundaries_for_subscription_and_charges?" do
    subject { invoice.has_different_boundaries_for_subscription_and_charges?(subscription) }

    let(:invoice) { invoice_subscription.invoice }
    let(:subscription) { invoice_subscription.subscription }
    let(:customer) { subscription.customer }
    let(:from_datetime) { DateTime.parse("2024-01-01 00:00:00") }
    let(:to_datetime) { DateTime.parse("2024-01-31 23:59:59") }
    let(:charges_from_datetime) { DateTime.parse("2024-01-01 00:00:00") }
    let(:charges_to_datetime) { DateTime.parse("2024-01-31 23:59:59") }

    let(:invoice_subscription) do
      create(
        :invoice_subscription,
        from_datetime:,
        to_datetime:,
        charges_from_datetime:,
        charges_to_datetime:
      )
    end

    it { is_expected.to be(false) }

    context "when only from_datetime differs" do
      let(:charges_from_datetime) { DateTime.parse("2024-01-02 00:00:00") }

      it { is_expected.to be(false) }
    end

    context "when only to_datetime differs" do
      let(:charges_to_datetime) { DateTime.parse("2024-01-30 23:59:59") }

      it { is_expected.to be(false) }
    end

    context "when both from_datetime and to_datetime differ" do
      let(:charges_from_datetime) { DateTime.parse("2024-01-02 00:00:00") }
      let(:charges_to_datetime) { DateTime.parse("2024-01-30 23:59:59") }

      it { is_expected.to be(true) }
    end

    context "with customer timezone" do
      let(:customer) { create(:customer, timezone: "America/New_York") }
      let(:subscription) { create(:subscription, customer:) }
      let(:from_datetime) { DateTime.parse("2024-01-01 05:00:00 UTC") }
      let(:to_datetime) { DateTime.parse("2024-02-01 04:59:59 UTC") }
      let(:charges_from_datetime) { DateTime.parse("2024-01-02 05:00:00 UTC") }
      let(:charges_to_datetime) { DateTime.parse("2024-02-02 04:59:59 UTC") }

      let(:invoice_subscription) do
        create(
          :invoice_subscription,
          subscription:,
          from_datetime:,
          to_datetime:,
          charges_from_datetime:,
          charges_to_datetime:
        )
      end

      it { is_expected.to be(true) }
    end

    context "when dates are at boundary edges and dates conver to same day in customer timezone" do
      let(:from_datetime) { DateTime.parse("2024-01-01 00:00:00") }
      let(:to_datetime) { DateTime.parse("2024-01-31 23:59:59") }
      let(:charges_from_datetime) { DateTime.parse("2024-01-01 00:00:01") }
      let(:charges_to_datetime) { DateTime.parse("2024-01-31 23:59:58") }

      it { is_expected.to be(false) }
    end
  end

  describe "#has_different_boundaries_for_subscription_and_fixed_charges?" do
    subject { invoice.has_different_boundaries_for_subscription_and_fixed_charges?(subscription) }

    let(:invoice) { invoice_subscription.invoice }
    let(:subscription) { invoice_subscription.subscription }
    let(:customer) { subscription.customer }
    let(:from_datetime) { DateTime.parse("2024-01-01 00:00:00") }
    let(:to_datetime) { DateTime.parse("2024-01-31 23:59:59") }
    let(:fixed_charges_from_datetime) { DateTime.parse("2024-01-01 00:00:00") }
    let(:fixed_charges_to_datetime) { DateTime.parse("2024-01-31 23:59:59") }

    let(:invoice_subscription) do
      create(
        :invoice_subscription,
        from_datetime:,
        to_datetime:,
        fixed_charges_from_datetime:,
        fixed_charges_to_datetime:
      )
    end

    it { is_expected.to be(false) }

    context "when only from_datetime differs" do
      let(:fixed_charges_from_datetime) { DateTime.parse("2024-01-02 00:00:00") }

      it { is_expected.to be(false) }
    end

    context "when only to_datetime differs" do
      let(:fixed_charges_to_datetime) { DateTime.parse("2024-01-30 23:59:59") }

      it { is_expected.to be(false) }
    end

    context "when both from_datetime and to_datetime differ" do
      let(:fixed_charges_from_datetime) { DateTime.parse("2024-01-02 00:00:00") }
      let(:fixed_charges_to_datetime) { DateTime.parse("2024-01-30 23:59:59") }

      it { is_expected.to be(true) }
    end

    context "with customer timezone" do
      let(:customer) { create(:customer, timezone: "America/New_York") }
      let(:subscription) { create(:subscription, customer:) }
      let(:from_datetime) { DateTime.parse("2024-01-01 05:00:00 UTC") }
      let(:to_datetime) { DateTime.parse("2024-02-01 04:59:59 UTC") }
      let(:fixed_charges_from_datetime) { DateTime.parse("2024-01-02 05:00:00 UTC") }
      let(:fixed_charges_to_datetime) { DateTime.parse("2024-02-02 04:59:59 UTC") }

      let(:invoice_subscription) do
        create(
          :invoice_subscription,
          subscription:,
          from_datetime:,
          to_datetime:,
          fixed_charges_from_datetime:,
          fixed_charges_to_datetime:
        )
      end

      it { is_expected.to be(true) }
    end

    context "when dates are at boundary edges and dates conver to same day in customer timezone" do
      let(:from_datetime) { DateTime.parse("2024-01-01 00:00:00") }
      let(:to_datetime) { DateTime.parse("2024-01-31 23:59:59") }
      let(:fixed_charges_from_datetime) { DateTime.parse("2024-01-01 00:00:01") }
      let(:fixed_charges_to_datetime) { DateTime.parse("2024-01-31 23:59:58") }

      it { is_expected.to be(false) }
    end
  end

  describe "#subscription_fees" do
    let(:invoice_subscription) { create(:invoice_subscription) }

    it "returns the fees of the corresponding invoice_subscription" do
      invoice = invoice_subscription.invoice
      subscription = invoice_subscription.subscription
      fee = create(:fee, subscription_id: subscription.id, invoice_id: invoice.id)

      expect(invoice.subscription_fees(subscription.id)).to eq([fee])
    end
  end

  describe "#recurring_fees" do
    let(:invoice_subscription) { create(:invoice_subscription) }
    let(:invoice) { invoice_subscription.invoice }
    let(:subscription) { invoice_subscription.subscription }
    let(:billable_metric) { create(:sum_billable_metric, organization: subscription.organization, recurring: true) }
    let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:, pay_in_advance: false) }
    let(:fee) { create(:charge_fee, subscription:, invoice:, charge:) }

    it "returns the fees of the corresponding invoice_subscription" do
      expect(invoice.recurring_fees(subscription.id)).to eq([fee])
    end

    context "when charge is pay_in_advance" do
      let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:, pay_in_advance: true) }

      it "returns the fees of the corresponding invoice_subscription" do
        expect(invoice.recurring_fees(subscription.id)).to eq([])
      end
    end
  end

  describe "#recurring_breakdown" do
    let(:invoice_subscription) { create(:invoice_subscription) }
    let(:invoice) { invoice_subscription.invoice }
    let(:subscription) { invoice_subscription.subscription }
    let(:billable_metric) { create(:sum_billable_metric, organization: subscription.organization, recurring: true) }
    let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:, pay_in_advance: false) }
    let(:fee) { create(:charge_fee, subscription:, invoice:, charge:) }

    it "returns the fees of the corresponding invoice_subscription" do
      expect(invoice.recurring_breakdown(fee)).to eq([])
    end

    context "with charge filter" do
      let(:charge_filter) { create(:charge_filter, charge:) }

      before { fee.update(charge_filter:) }

      it "returns the fees of the corresponding invoice_subscription" do
        expect(invoice.recurring_breakdown(fee)).to eq([])
      end
    end

    context "with events on a prorated recurring charge" do
      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, organization:, customer:) }
      let(:charge) { create(:standard_charge, organization:, plan: subscription.plan, billable_metric:, prorated: true) }

      let(:subscription) do
        create(
          :subscription,
          organization:,
          customer:,
          subscription_at: Time.zone.parse("2022-12-01 00:00:00"),
          started_at: Time.zone.parse("2022-12-01 00:00:00"),
          billing_time: :anniversary
        )
      end

      let(:fee) do
        create(
          :charge_fee,
          organization:,
          invoice:,
          subscription:,
          charge:,
          properties: {
            "charges_from_datetime" => "2023-05-01T00:00:00Z",
            "charges_to_datetime" => "2023-05-31T23:59:59Z",
            "charges_duration" => 31
          }
        )
      end

      context "when the billable metric is a sum_agg" do
        let(:billable_metric) do
          create(:sum_billable_metric, organization:, field_name: "total_count", recurring: true)
        end

        before do
          create(
            :event,
            organization:,
            subscription:,
            code: billable_metric.code,
            timestamp: Time.zone.parse("2023-04-10 00:00:00"),
            properties: {"total_count" => 12}
          )
          create(
            :event,
            organization:,
            subscription:,
            code: billable_metric.code,
            timestamp: Time.zone.parse("2023-05-11 00:00:00"),
            properties: {"total_count" => 5}
          )
        end

        it "returns the persisted units and the units added during the period" do
          breakdown = invoice.recurring_breakdown(fee)

          expect(breakdown.map { |item| [item.date.to_s, item.action, item.amount.to_i, item.duration, item.total_duration] })
            .to eq(
              [
                ["2023-05-01", "add", 12, 31, 31],
                ["2023-05-11", "add", 5, 21, 31]
              ]
            )
        end
      end

      context "when the billable metric is a unique_count_agg" do
        let(:billable_metric) do
          create(:unique_count_billable_metric, organization:, field_name: "unique_id", recurring: true)
        end

        before do
          create(
            :event,
            organization:,
            subscription:,
            code: billable_metric.code,
            timestamp: Time.zone.parse("2023-04-10 00:00:00"),
            properties: {"unique_id" => "111"}
          )
          create(
            :event,
            organization:,
            subscription:,
            code: billable_metric.code,
            timestamp: Time.zone.parse("2023-05-11 00:00:00"),
            properties: {"unique_id" => "222"}
          )
        end

        it "returns the persisted item and the item added during the period" do
          breakdown = invoice.recurring_breakdown(fee)

          expect(breakdown.map { |item| [item.date.to_s, item.action, item.amount, item.duration, item.total_duration] })
            .to eq(
              [
                ["2023-05-01", "add", 1, 31, 31],
                ["2023-05-11", "add", 1, 21, 31]
              ]
            )
        end
      end

      context "when the aggregation type is not supported" do
        let(:billable_metric) { create(:weighted_sum_billable_metric, organization:, recurring: true) }
        let(:charge) { create(:standard_charge, organization:, plan: subscription.plan, billable_metric:) }

        it "raises a NotImplementedError" do
          expect { invoice.recurring_breakdown(fee) }.to raise_error(NotImplementedError)
        end
      end
    end
  end

  describe "#document_invoice_name" do
    let(:organization) { create(:organization, name: "LAGO", country: "FR") }
    let(:billing_entity) { create(:billing_entity, organization:, country: "FR") }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:, billing_entity:) }

    it "returns the correct name for EU country" do
      expect(invoice.document_invoice_name).to eq("Invoice")
    end

    context "when invoice is self billed" do
      let(:invoice) { create(:invoice, :self_billed, customer:, organization:, billing_entity:) }

      it "returns the correct name for EU country" do
        expect(invoice.document_invoice_name).to eq("Self-billing invoice")
      end
    end

    context "when billing entity country is Australia" do
      let(:billing_entity) { create(:billing_entity, organization:, country: "AU") }

      it "returns the correct name that includes keyword tax" do
        expect(invoice.document_invoice_name).to eq("Tax invoice")
      end
    end

    context "when the billing entity country is in TAX_INVOICE_LABEL_COUNTRIES" do
      let(:country) { Invoice::TAX_INVOICE_LABEL_COUNTRIES.sample }
      let(:billing_entity) { create(:billing_entity, organization:, country:) }

      it "returns the correct tax invoice name" do
        expect(invoice.document_invoice_name).to eq(I18n.t("invoice.document_tax_name"))
      end
    end

    context "when the billing entity country differs from the organization country" do
      let(:organization) { create(:organization, name: "LAGO", country: "FR") }
      let(:billing_entity) { create(:billing_entity, organization:, country: "SG") }

      it "uses the billing entity country to determine the tax invoice name" do
        expect(invoice.document_invoice_name).to eq("Tax invoice")
      end
    end

    context "when it is credit invoice" do
      let(:invoice) { create(:invoice, customer:, organization:, billing_entity:, invoice_type: :credit) }

      it "returns the correct name for EU country" do
        expect(invoice.document_invoice_name).to eq("Advance invoice")
      end
    end

    context "when it is an advance_charges invoice" do
      let(:invoice) { create(:invoice, customer:, organization:, billing_entity:, invoice_type: :advance_charges) }

      it "returns the paid invoice name" do
        expect(invoice.document_invoice_name).to eq(I18n.t("invoice.paid_invoice"))
      end

      context "when the billing entity country is in TAX_INVOICE_LABEL_COUNTRIES" do
        let(:billing_entity) { create(:billing_entity, organization:, country: "AU") }

        it "returns the paid tax invoice name" do
          expect(invoice.document_invoice_name).to eq(I18n.t("invoice.paid_tax_invoice"))
        end
      end
    end

    context "when it is a regenerated advance_charges invoice" do
      let(:voided_invoice) { create(:invoice, :voided, customer:, organization:, billing_entity:, invoice_type: :advance_charges) }
      let(:invoice) do
        create(:invoice, customer:, organization:, billing_entity:, invoice_type: :advance_charges, voided_invoice_id: voided_invoice.id)
      end

      it "returns the standard invoice name" do
        expect(invoice.document_invoice_name).to eq("Invoice")
      end

      context "when the billing entity country is in TAX_INVOICE_LABEL_COUNTRIES" do
        let(:billing_entity) { create(:billing_entity, organization:, country: "AU") }

        it "returns the standard tax invoice name" do
          expect(invoice.document_invoice_name).to eq("Tax invoice")
        end
      end
    end

    context "when it is a credit purchase invoice" do
      let(:invoice) { create(:invoice, :credit_purchase, customer:, organization:, billing_entity:) }

      it "returns the advance invoice name" do
        expect(invoice.document_invoice_name).to eq("Advance invoice")
      end

      context "when the purchase carries taxes" do
        let(:invoice) { create(:invoice, :credit_purchase, customer:, organization:, billing_entity:, taxes_amount_cents: 1_600) }

        it "returns the advance invoice name" do
          expect(invoice.document_invoice_name).to eq("Advance invoice")
        end
      end

      context "when the billing entity country is in TAX_INVOICE_LABEL_COUNTRIES" do
        let(:billing_entity) { create(:billing_entity, organization:, country: "AU") }

        it "keeps the advance invoice name" do
          expect(invoice.document_invoice_name).to eq("Advance invoice")
        end

        context "when the purchase carries taxes" do
          let(:invoice) { create(:invoice, :credit_purchase, customer:, organization:, billing_entity:, taxes_amount_cents: 1_600) }

          it "returns the tax invoice name" do
            expect(invoice.document_invoice_name).to eq("Tax invoice")
          end
        end
      end
    end
  end

  describe "#charge_pay_in_advance_proration_range" do
    let(:invoice_subscription) { create(:invoice_subscription, subscription:) }
    let(:invoice) { invoice_subscription.invoice }
    let(:subscription) { create(:subscription, started_at: timestamp - 1.year) }
    let(:timestamp) { DateTime.parse("2023-07-25 00:00:00 UTC") }
    let(:event) { create(:event, subscription_id: subscription.id, timestamp:) }
    let(:billable_metric) { create(:sum_billable_metric, organization: subscription.organization, recurring: true) }
    let(:fee) { create(:charge_fee, subscription:, invoice:, charge:, pay_in_advance_event_id: event.id, pay_in_advance_event_transaction_id: event.transaction_id) }
    let(:charge) do
      create(:standard_charge, plan: subscription.plan, billable_metric:, pay_in_advance: true, prorated: true)
    end

    it "returns the fees of the corresponding invoice_subscription" do
      expect(invoice.charge_pay_in_advance_proration_range(fee, event.timestamp)).to include(
        period_duration: 31,
        number_of_days: 7
      )
    end
  end

  describe "#subscription_gated?" do
    subject(:subscription_gated?) { invoice.subscription_gated? }

    before { invoice }

    context "when invoice is not open" do
      let(:invoice) { create(:invoice) }

      it { is_expected.to be(false) }
    end

    context "when invoice is open" do
      let(:invoice) do
        create(
          :invoice,
          :open,
          :with_subscriptions,
          subscriptions: [subscription],
          organization: subscription.organization,
          customer: subscription.customer
        )
      end

      context "when subscription is gated" do
        let(:subscription) { create(:subscription, :incomplete) }

        before do
          create(:subscription_activation_rule, subscription:, status: "pending")
        end

        it { is_expected.to be(true) }
      end

      context "when subscription is not gated" do
        let(:subscription) { create(:subscription, :incomplete) }

        it { is_expected.to be(false) }
      end
    end
  end

  describe "#subscription_payment_gated?" do
    subject(:subscription_payment_gated?) { invoice.subscription_payment_gated? }

    before { invoice }

    context "when invoice is not open" do
      let(:invoice) { create(:invoice) }

      it { is_expected.to be(false) }
    end

    context "when invoice is open" do
      let(:invoice) do
        create(
          :invoice,
          :open,
          :with_subscriptions,
          subscriptions: [subscription],
          organization: subscription.organization,
          customer: subscription.customer
        )
      end

      context "when subscription is payment-gated" do
        let(:subscription) { create(:subscription, :incomplete) }

        before do
          create(:subscription_activation_rule, subscription:, status: "pending")
        end

        it { is_expected.to be(true) }
      end

      context "when subscription is not gated" do
        let(:subscription) { create(:subscription, :incomplete) }

        it { is_expected.to be(false) }
      end
    end
  end

  describe "#gated?" do
    subject(:gated?) { invoice.gated? }

    let(:status) { :open }

    context "when the invoice is a credit purchase" do
      let(:invoice) { build(:invoice, :credit_purchase, status:) }

      it { is_expected.to be(true) }

      context "when the invoice is closed" do
        let(:status) { :closed }

        it { is_expected.to be(false) }
      end

      context "when the invoice is finalized" do
        let(:status) { :finalized }

        it { is_expected.to be(false) }
      end
    end

    context "when the invoice has a gated subscription" do
      let(:subscription) { create(:subscription, :incomplete) }
      let(:invoice) do
        create(
          :invoice,
          :with_subscriptions,
          status:,
          subscriptions: [subscription],
          organization: subscription.organization,
          customer: subscription.customer
        )
      end

      before { create(:subscription_activation_rule, subscription:, status: "pending") }

      it { is_expected.to be(true) }

      context "when the invoice is finalized" do
        let(:status) { :finalized }

        it { is_expected.to be(false) }
      end
    end

    context "when the invoice has no gated subscription" do
      let(:invoice) { create(:invoice, :subscription, status:) }

      it { is_expected.to be(false) }
    end
  end

  describe "#applies_customer_credits?" do
    subject(:applies_customer_credits?) { invoice.applies_customer_credits? }

    context "when the invoice is a subscription invoice" do
      let(:invoice) { build(:invoice, :subscription) }

      it { is_expected.to be(true) }
    end

    context "when the invoice is a one-off" do
      let(:invoice) { build(:invoice, invoice_type: :one_off) }

      it { is_expected.to be(false) }
    end

    context "when the invoice is a credit purchase" do
      let(:invoice) { build(:invoice, :credit_purchase) }

      it { is_expected.to be(false) }
    end
  end

  describe "#credit_purchase_awaiting_taxes?" do
    subject(:credit_purchase_awaiting_taxes?) { invoice.credit_purchase_awaiting_taxes? }

    let(:invoice) { build(:invoice, :credit_purchase, status:, tax_status:) }
    let(:status) { :open }
    let(:tax_status) { :pending }

    it { is_expected.to be(true) }

    context "when the invoice is a draft" do
      let(:status) { :draft }

      it { is_expected.to be(false) }
    end

    context "when the invoice is closed" do
      let(:status) { :closed }

      it { is_expected.to be(false) }
    end

    context "when the taxes succeeded" do
      let(:tax_status) { :succeeded }

      it { is_expected.to be(false) }
    end

    context "when the invoice is a subscription invoice" do
      let(:invoice) { build(:invoice, :subscription, status:, tax_status:) }

      it { is_expected.to be(false) }
    end
  end

  describe "#assign_pending_tax_statuses" do
    subject(:assign_statuses) { invoice.assign_pending_tax_statuses(finalizing:) }

    let(:finalizing) { true }
    let(:status) { :generating }
    let(:subscription) { create(:subscription) }
    let(:gated_subscription) do
      create(:subscription, :incomplete, :with_activation_rules,
        activation_rules_config: [{type: "payment", timeout_hours: 48, status: "pending"}])
    end
    let(:invoice) do
      create(
        :invoice,
        :with_subscriptions,
        status:,
        subscriptions: [subscription],
        organization: subscription.organization,
        customer: subscription.customer
      )
    end

    it "assigns both statuses without saving the invoice" do
      assign_statuses

      expect(invoice).to have_attributes(status: "pending", tax_status: "pending")
      expect(described_class.find(invoice.id)).to have_attributes(status: "generating", tax_status: nil)
    end

    context "when the invoice is open and its subscription is not gated" do
      let(:status) { :open }

      it "assigns the pending status" do
        assign_statuses

        expect(invoice).to have_attributes(status: "pending", tax_status: "pending")
      end
    end

    context "when the invoice is open and its subscription is gated" do
      let(:status) { :open }
      let(:subscription) { gated_subscription }

      it "keeps the invoice open" do
        assign_statuses

        expect(invoice).to have_attributes(status: "open", tax_status: "pending")
      end
    end

    context "when the invoice is not open and its subscription is gated" do
      let(:subscription) { gated_subscription }

      # Only an open invoice counts as gated.
      it "assigns the pending status to the invoice" do
        assign_statuses

        expect(invoice).to have_attributes(status: "pending", tax_status: "pending")
      end
    end

    context "when the invoice is an open credit purchase" do
      let(:invoice) { create(:invoice, :credit_purchase, status:) }
      let(:status) { :open }

      it "assigns the pending status to the credit purchase" do
        assign_statuses

        expect(invoice).to have_attributes(status: "pending", tax_status: "pending")
      end
    end

    context "when not finalizing" do
      let(:finalizing) { false }
      let(:status) { :draft }

      it "keeps the status of the invoice" do
        assign_statuses

        expect(invoice).to have_attributes(status: "draft", tax_status: "pending")
      end
    end
  end

  describe "#receipt_awaits_finalization?" do
    subject(:receipt_awaits_finalization?) { invoice.receipt_awaits_finalization? }

    let(:invoice) { build(:invoice, :credit_purchase, status:) }
    let(:status) { :open }

    it { is_expected.to be(true) }

    context "when the purchase is closed" do
      let(:status) { :closed }

      it { is_expected.to be(true) }
    end

    context "when the purchase is finalized" do
      let(:status) { :finalized }

      it { is_expected.to be(false) }
    end

    context "when the invoice is a subscription invoice" do
      let(:invoice) { build(:invoice, :subscription, status:) }

      it { is_expected.to be(false) }
    end
  end

  describe "#credit_purchase_finalizes_before_payment?" do
    subject(:credit_purchase_finalizes_before_payment?) { invoice.credit_purchase_finalizes_before_payment? }

    let(:invoice) { create(:invoice, :credit_purchase, status: :open) }
    let(:invoice_requires_successful_payment) { false }

    before do
      create(
        :catalog_wallet_transaction,
        :pending,
        organization: invoice.organization,
        invoice:,
        invoice_requires_successful_payment:,
        purchase_amount_cents: 8_000
      )
    end

    it { is_expected.to be(true) }

    context "when the entry leaves the payment requirement unset" do
      let(:invoice_requires_successful_payment) { nil }

      it { is_expected.to be(false) }
    end

    context "when the entry requires the payment" do
      let(:invoice_requires_successful_payment) { true }

      it { is_expected.to be(false) }
    end

    context "when the invoice is not a purchase" do
      let(:invoice) { create(:invoice, :subscription, status: :open) }

      it { is_expected.to be(false) }
    end

    context "without an entry" do
      subject(:credit_purchase_finalizes_before_payment?) { other_invoice.credit_purchase_finalizes_before_payment? }

      let(:other_invoice) { create(:invoice, :credit_purchase, status: :open) }

      it { is_expected.to be(false) }
    end
  end

  describe "#has_non_voided_credit_notes?" do
    let(:invoice) { create(:invoice) }

    context "when there are no credit notes" do
      it "returns false" do
        expect(invoice.has_non_voided_credit_notes?).to be(false)
      end
    end

    context "when there are only voided credit notes" do
      before { create(:credit_note, invoice:, credit_status: :voided) }

      it "returns false" do
        expect(invoice.has_non_voided_credit_notes?).to be(false)
      end
    end

    context "when there are non-voided credit notes" do
      before do
        create(:credit_note, invoice:, credit_status: :available)
        create(:credit_note, invoice:, credit_status: :voided)
      end

      it "returns true" do
        expect(invoice.has_non_voided_credit_notes?).to be(true)
      end
    end

    context "when the value is preloaded" do
      before { invoice.aggregation_cache[:has_non_voided_credit_notes?] = true }

      it "returns the cached value" do
        expect(invoice.has_non_voided_credit_notes?).to be(true)
      end
    end
  end

  describe "#voidable?" do
    subject(:voidable) { invoice.voidable? }

    context "when payment disputed was lost" do
      let(:payment_dispute_lost_at) { DateTime.current - 1.day }

      context "when invoice has a voided credit note" do
        let(:invoice) { create(:invoice, status:, payment_status:, payment_dispute_lost_at:) }

        before { create(:credit_note, credit_status: :voided, invoice:) }

        context "when invoice is finalized" do
          let(:status) { :finalized }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            it "returns false" do
              expect(voidable).to be false
            end
          end
        end
      end

      context "when invoice has a non-voided credit note" do
        let(:invoice) { create(:invoice, status:, payment_status:, payment_dispute_lost_at:) }

        before { create(:credit_note, invoice:) }

        context "when invoice is finalized" do
          let(:status) { :finalized }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            it "returns false" do
              expect(voidable).to be false
            end
          end
        end
      end

      context "when invoice has no credit notes" do
        let(:invoice) { build_stubbed(:invoice, status:, payment_status:, payment_dispute_lost_at:) }

        context "when invoice is not finalized" do
          let(:status) { :draft }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            it "returns false" do
              expect(voidable).to be false
            end
          end
        end

        context "when invoice is finalized" do
          let(:status) { :finalized }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            it "returns false" do
              expect(voidable).to be false
            end
          end
        end
      end
    end

    context "when payment is not disputed" do
      let(:payment_dispute_lost_at) { nil }

      context "when invoice has a voided credit note" do
        let(:invoice) { create(:invoice, status:, payment_status:, payment_dispute_lost_at:, total_paid_amount_cents:) }

        before { create(:credit_note, credit_status: :voided, invoice:) }

        context "when invoice is not finalized" do
          let(:status) { [:draft, :voided].sample }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end
        end

        context "when invoice is finalized" do
          let(:status) { :finalized }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns true" do
                expect(voidable).to be true
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns true" do
                expect(voidable).to be true
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end
        end
      end

      context "when invoice has a non-voided credit note" do
        let(:invoice) { create(:invoice, status:, payment_status:, payment_dispute_lost_at:) }

        before { create(:credit_note, invoice:) }

        context "when invoice is not finalized" do
          let(:status) { [:draft, :voided].sample }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end
        end

        context "when invoice is finalized" do
          let(:status) { :finalized }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            context "when total paid amount is zero" do
              let(:total_paid_amount_cents) { 0 }

              it "returns false" do
                expect(voidable).to be false
              end
            end

            context "when total paid amount is not zero" do
              let(:total_paid_amount_cents) { 1 }

              it "returns false" do
                expect(voidable).to be false
              end
            end
          end
        end
      end

      context "when invoice has no credit notes" do
        let(:invoice) { build_stubbed(:invoice, status:, payment_status:, payment_dispute_lost_at:) }

        context "when invoice is not finalized" do
          let(:status) { [:draft, :voided].sample }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            it "returns false" do
              expect(voidable).to be false
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            it "returns false" do
              expect(voidable).to be false
            end
          end
        end

        context "when invoice is finalized" do
          let(:status) { :finalized }

          context "when invoice is payment_pending" do
            let(:payment_status) { :pending }

            it "returns true" do
              expect(voidable).to be true
            end
          end

          context "when invoice is payment_failed" do
            let(:payment_status) { :failed }

            it "returns true" do
              expect(voidable).to be true
            end
          end

          context "when invoice is payment_succeeded" do
            let(:payment_status) { :succeeded }

            it "returns false" do
              expect(voidable).to be false
            end
          end
        end
      end
    end
  end

  describe "#mark_as_voided!" do
    subject(:force_void_call) { invoice.void! }

    context "when invoice is finalized" do
      let(:invoice) { build(:invoice, status: :finalized, ready_for_payment_processing: true, payment_overdue: true) }

      it "changes the status to voided and disables payment processing" do
        expect { force_void_call }.to change(invoice, :status).from("finalized").to("voided")
          .and change(invoice, :ready_for_payment_processing).from(true).to(false)
          .and change(invoice, :payment_overdue).from(true).to(false)
      end
    end
  end

  describe "#mark_as_dispute_lost!" do
    subject(:mark_as_dispute_lost_call) { invoice.mark_as_dispute_lost! }

    context "when record is new" do
      let(:invoice) { build(:invoice, payment_dispute_lost_at:, payment_overdue: true) }

      context "when payment is not disputed" do
        let(:payment_dispute_lost_at) { nil }

        it "changes payment disputed lost date" do
          expect { mark_as_dispute_lost_call }.to change(invoice, :payment_dispute_lost_at).from(nil)
            .and change(invoice, :payment_overdue).from(true).to(false)
        end
      end

      context "when payment is disputed" do
        let(:payment_dispute_lost_at) { DateTime.current - 1.day }

        it "does not change payment dispute lost date" do
          expect { mark_as_dispute_lost_call }.not_to change(invoice, :payment_dispute_lost_at)
        end
      end
    end

    context "when record already exists" do
      let(:invoice) { create(:invoice, payment_dispute_lost_at:) }

      context "when payment is not disputed" do
        let(:payment_dispute_lost_at) { nil }

        it "changes payment dispute lost date" do
          expect { mark_as_dispute_lost_call }.to change(invoice, :payment_dispute_lost_at).from(nil)
        end
      end

      context "when payment is disputed" do
        let(:payment_dispute_lost_at) { DateTime.current - 1.day }

        it "does not change payment dispute lost date" do
          expect { mark_as_dispute_lost_call }.not_to change(invoice, :payment_dispute_lost_at)
        end
      end
    end
  end

  describe "#refundable_payment" do
    subject(:refundable_payment) { invoice.refundable_payment }

    let(:invoice) { create(:invoice, organization:) }

    context "without payments" do
      it { is_expected.to be_nil }
    end

    context "with succeeded invoice payments" do
      let(:older_payment) { create(:payment, payable: invoice, payable_payment_status: "succeeded", created_at: 2.days.ago) }
      let(:latest_payment) { create(:payment, payable: invoice, payable_payment_status: "succeeded", created_at: 1.day.ago) }

      before do
        older_payment
        latest_payment
      end

      it { is_expected.to eq(latest_payment) }
    end

    context "with only a failed invoice payment" do
      before { create(:payment, payable: invoice, payable_payment_status: "failed") }

      it { is_expected.to be_nil }
    end

    context "with a payment request covering the invoice" do
      let(:payment_request) { create(:payment_request, :succeeded, customer: invoice.customer, invoices: [invoice]) }
      let(:request_payment) { create(:payment, payable: payment_request, payable_payment_status: "succeeded") }

      before { request_payment }

      it { is_expected.to eq(request_payment) }

      context "when the invoice also has a succeeded payment" do
        let(:invoice_payment) { create(:payment, payable: invoice, payable_payment_status: "succeeded") }

        before { invoice_payment }

        it { is_expected.to eq(invoice_payment) }
      end

      context "when the invoice also has a failed payment" do
        before { create(:payment, payable: invoice, payable_payment_status: "failed") }

        it { is_expected.to eq(request_payment) }
      end

      context "when the payment request is not succeeded" do
        let(:payment_request) { create(:payment_request, :failed, customer: invoice.customer, invoices: [invoice]) }

        it { is_expected.to be_nil }
      end

      context "when the payment request payment is not succeeded" do
        let(:request_payment) { create(:payment, payable: payment_request, payable_payment_status: "failed") }

        it { is_expected.to be_nil }
      end
    end

    context "with a succeeded payment request for another invoice" do
      let(:other_invoice) { create(:invoice, organization:, customer: invoice.customer) }
      let(:payment_request) { create(:payment_request, :succeeded, customer: invoice.customer, invoices: [other_invoice]) }

      before { create(:payment, payable: payment_request, payable_payment_status: "succeeded") }

      it { is_expected.to be_nil }
    end
  end

  describe "#open_provider_payment" do
    subject(:open_provider_payment) { invoice.open_provider_payment }

    let(:invoice) { create(:invoice, organization:) }

    context "without payments" do
      it "returns nil" do
        expect(open_provider_payment).to be_nil
      end
    end

    context "with settled payments only" do
      before do
        create(:payment, payable: invoice, payable_payment_status: "failed")
        create(:payment, payable: invoice, payable_payment_status: "succeeded")
      end

      it "ignores the settled payments" do
        expect(open_provider_payment).to be_nil
      end
    end

    context "with a pending payment" do
      let(:payment) { create(:payment, payable: invoice, payable_payment_status: "pending") }

      before { payment }

      it "returns the pending payment" do
        expect(open_provider_payment).to eq(payment)
      end

      context "when it fails after a first read" do
        before do
          invoice.payments.load
          invoice.open_provider_payment
          Payment.find(payment.id).update!(payable_payment_status: "failed")
        end

        it "reads the current status" do
          expect(open_provider_payment).to be_nil
        end
      end
    end

    context "with a processing payment" do
      let(:payment) { create(:payment, payable: invoice, payable_payment_status: "processing") }

      before { payment }

      it "returns the processing payment" do
        expect(open_provider_payment).to eq(payment)
      end
    end

    context "with an open payment that is not a provider payment" do
      let(:invoice) { create(:invoice, organization:, total_amount_cents: 200) }

      before { create(:payment, :x402_payment, payable: invoice, payable_payment_status: "pending") }

      it "ignores the payment" do
        expect(open_provider_payment).to be_nil
      end
    end

    context "with an open payment on a payment request covering the invoice" do
      let(:payment_request) { create(:payment_request, customer: invoice.customer, invoices: [invoice]) }

      before { create(:payment, payable: payment_request, payable_payment_status: "pending") }

      # Current behaviour: only the payments attached to the invoice itself are read.
      it "ignores the payment of the request" do
        expect(open_provider_payment).to be_nil
      end
    end
  end

  describe "#available_to_credit_amount_cents" do
    context "with created fee" do
      before do
        invoice_subscription = create(:invoice_subscription, invoice:)
        subscription = invoice_subscription.subscription
        billable_metric = create(:unique_count_billable_metric, organization: subscription.organization)
        charge = create(:standard_charge, plan: subscription.plan, billable_metric:)
        create(:charge_fee, subscription:, invoice:, charge:, amount_cents: 133, taxes_rate: 20, taxes_amount_cents: 27, taxes_precise_amount_cents: 26.6)
        invoice.update(fees_amount_cents: 133, taxes_amount_cents: 27, sub_total_including_taxes_amount_cents: 160)
      end

      context "when invoice v1" do
        let(:invoice) { create(:invoice, version_number: 1) }

        it "returns 0" do
          expect(invoice.available_to_credit_amount_cents).to eq(0)
        end
      end

      context "when invoice is credit" do
        let(:invoice) { create(:invoice, :credit) }

        it "returns 160" do
          expect(invoice.available_to_credit_amount_cents).to eq(160)
        end
      end

      context "when draft" do
        let(:invoice) { create(:invoice, :draft) }

        it "returns 0" do
          expect(invoice.available_to_credit_amount_cents).to eq(0)
        end
      end

      it "returns the expected creditable amount in cents" do
        expect(invoice.available_to_credit_amount_cents).to eq(160)
      end
    end

    context "when fees sum is zero" do
      let(:invoice_subscription) { create(:invoice_subscription) }
      let(:invoice) { invoice_subscription.invoice }
      let(:subscription) { invoice_subscription.subscription }
      let(:billable_metric) { create(:unique_count_billable_metric, organization: subscription.organization) }
      let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:) }

      before do
        create(:charge_fee, subscription:, invoice:, charge:, amount_cents: 0, taxes_rate: 20)
      end

      it "returns 0" do
        expect(invoice.available_to_credit_amount_cents).to eq(0)
      end
    end

    context "when invoice v3 with coupons" do
      let(:invoice) do
        create(
          :invoice,
          fees_amount_cents: 200,
          coupons_amount_cents: 20,
          progressive_billing_credit_amount_cents:,
          taxes_amount_cents: 36,
          sub_total_including_taxes_amount_cents: 216 - progressive_billing_credit_amount_cents,
          total_amount_cents: 216,
          taxes_rate: 20,
          version_number: 3
        )
      end

      let(:invoice_subscription) { create(:invoice_subscription, invoice:) }
      let(:subscription) { invoice_subscription.subscription }
      let(:billable_metric) do
        create(:unique_count_billable_metric, organization: subscription.organization)
      end
      let(:charge) do
        create(:standard_charge, plan: subscription.plan, billable_metric:)
      end
      let(:fee) do
        create(
          :charge_fee,
          subscription:,
          invoice:,
          charge:,
          amount_cents: 200,
          precise_coupons_amount_cents: 20 + progressive_billing_credit_amount_cents,
          taxes_rate: 20,
          taxes_amount_cents: 36,
          taxes_precise_amount_cents: (180 - progressive_billing_credit_amount_cents) * 0.2
        )
      end

      let(:progressive_billing_credit_amount_cents) { 0 }

      before { fee }

      it "returns the expected creditable amount in cents" do
        expect(invoice.available_to_credit_amount_cents).to eq(216)
      end

      context "with progressive billing credit" do
        let(:progressive_billing_credit_amount_cents) { 2 }

        it "returns the expected creditable amount in cents" do
          expect(invoice.available_to_credit_amount_cents).to eq(214)
        end
      end
    end

    context "with provider taxes booked by position" do
      let(:invoice) { create(:invoice, fees_amount_cents: 16, taxes_amount_cents: 2, sub_total_including_taxes_amount_cents: 18, total_amount_cents: 18, version_number: 3) }

      before do
        [1, 1, 0, 0].each do |booked|
          create(:fee, invoice:, amount_cents: 4, taxes_rate: booked.zero? ? 0 : 10.55, taxes_amount_cents: booked, taxes_precise_amount_cents: 0.422 * booked)
        end
      end

      it "returns the booked invoice total" do
        expect(invoice.available_to_credit_amount_cents).to eq(18)
      end
    end

    context "with native fee taxes rounded once on the invoice" do
      let(:invoice) { create(:invoice, fees_amount_cents: 15, taxes_amount_cents: 2, sub_total_including_taxes_amount_cents: 17, total_amount_cents: 17, version_number: 3) }

      let(:taxes_precise_amount_cents) { 0.5 }

      before do
        create_list(:fee, 3, invoice:, amount_cents: 5, taxes_rate: 10, taxes_amount_cents: 1, taxes_precise_amount_cents:)
      end

      it "returns the invoice total rather than the sum of rounded fee taxes" do
        expect(invoice.available_to_credit_amount_cents).to eq(17)
      end

      context "with fees billed before exact taxes were stored" do
        let(:taxes_precise_amount_cents) { 0 }

        it "splits the invoice tax by the rounded fee taxes" do
          expect(invoice.available_to_credit_amount_cents).to eq(17)
        end
      end
    end

    context "with a coupon applied to one fee only" do
      let(:invoice) do
        create(:invoice, fees_amount_cents: 200, coupons_amount_cents: 20, taxes_amount_cents: 36, sub_total_including_taxes_amount_cents: 216, total_amount_cents: 216, version_number: 3)
      end
      let(:discounted_fee) do
        create(:fee, invoice:, amount_cents: 100, precise_coupons_amount_cents: 20, taxes_rate: 20, taxes_amount_cents: 16, taxes_precise_amount_cents: 16)
      end
      let(:full_price_fee) do
        create(:fee, invoice:, amount_cents: 100, taxes_rate: 20, taxes_amount_cents: 20, taxes_precise_amount_cents: 20)
      end

      before do
        discounted_fee
        create(:credit_note_item, credit_note: create(:credit_note, invoice:), fee: full_price_fee, amount_cents: 100, precise_amount_cents: 100)
      end

      it "returns what remains on the discounted fee" do
        expect(invoice.available_to_credit_amount_cents).to eq(80 + 16)
      end
    end

    context "when invoice is a credit purchase" do
      let(:invoice) do
        create(:invoice, :credit_purchase, status: :finalized, payment_status: :succeeded, fees_amount_cents: 1000,
          sub_total_including_taxes_amount_cents: 1000, total_amount_cents: 1000, total_paid_amount_cents: 400)
      end

      before { create(:credit_purchase_fee, invoice:, amount_cents: 1000, precise_amount_cents: 1000) }

      it "returns 0" do
        expect(invoice.available_to_credit_amount_cents).to eq(0)
      end
    end
  end

  describe ".file_url" do
    before do
      invoice.file.attach(
        io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.pdf"))),
        filename: "invoice.pdf",
        content_type: "application/pdf"
      )
    end

    it "returns the file url" do
      file_url = invoice.file_url

      expect(file_url).to be_present
      expect(file_url).to include(ENV["LAGO_API_URL"])
    end
  end

  describe ".xml_url" do
    before do
      invoice.xml_file.attach(
        io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.xml"))),
        filename: "invoice.xml",
        content_type: "application/xml"
      )
    end

    it "returns the xml file url" do
      xml_url = invoice.xml_url

      expect(xml_url).to be_present
      expect(xml_url).to include(ENV["LAGO_API_URL"])
    end
  end

  describe "#web_url" do
    it "returns the lago frontend url of the invoice overview page" do
      expect(invoice.web_url).to eq(
        URI.join(
          Rails.application.config.lago_front_url,
          "/#{invoice.organization.slug}/customer/#{invoice.customer_id}/",
          "invoice/#{invoice.id}/overview"
        ).to_s
      )
    end

    context "when the invoice is not visible" do
      let(:invoice) { create(:invoice, status: :closed) }

      it "returns nil" do
        expect(invoice.web_url).to be_nil
      end
    end
  end

  describe "#creditable_amount_cents" do
    let(:invoice) { create(:invoice, version_number:, status:, payment_status:, fees_amount_cents:, taxes_amount_cents:, coupons_amount_cents:, progressive_billing_credit_amount_cents:) }
    let(:fees_amount_cents) { 1000 }
    let(:taxes_amount_cents) { 200 }
    let(:coupons_amount_cents) { 100 }
    let(:progressive_billing_credit_amount_cents) { 50 }

    before do
      invoice_subscription = create(:invoice_subscription, invoice:)
      subscription = invoice_subscription.subscription
      billable_metric = create(:unique_count_billable_metric, organization: subscription.organization)
      charge = create(:standard_charge, plan: subscription.plan, billable_metric:)
      create(:charge_fee, subscription:, invoice:, charge:, amount_cents: 133, taxes_rate: 20, taxes_amount_cents: 27, taxes_precise_amount_cents: 26.6)
      invoice.update(fees_amount_cents: 133, taxes_amount_cents: 27, sub_total_including_taxes_amount_cents: 160)
    end

    context "when version_number is less than CREDIT_NOTES_MIN_VERSION" do
      let(:version_number) { 1 }
      let(:status) { :finalized }
      let(:payment_status) { :succeeded }

      it "returns 0" do
        expect(invoice.creditable_amount_cents).to eq(0)
      end
    end

    context "when invoice is a draft" do
      let(:version_number) { 2 }
      let(:status) { :draft }
      let(:payment_status) { :succeeded }

      it "returns 0" do
        expect(invoice.creditable_amount_cents).to eq(0)
      end
    end

    context "when all conditions are met" do
      let(:version_number) { 2 }
      let(:status) { :finalized }
      let(:payment_status) { :succeeded }

      it "returns the correct creditable amount" do
        expect(invoice.creditable_amount_cents).to eq(160)
      end
    end

    context "when invoice is a credit" do
      let(:invoice) { create(:invoice, :credit, version_number: 2, status: :finalized, payment_status: :succeeded, fees_amount_cents: 1000, taxes_amount_cents: 200, coupons_amount_cents: 100, progressive_billing_credit_amount_cents: 50) }

      it "returns the correct creditable amount" do
        expect(invoice.creditable_amount_cents).to eq(0)
      end
    end

    context "when invoice is a credit purchase" do
      let(:invoice) { create(:invoice, :credit_purchase, version_number: 2, status: :finalized, payment_status: :succeeded, total_amount_cents: 160, total_paid_amount_cents: 80) }

      before { create(:credit_purchase_fee, invoice:, amount_cents: 160, precise_amount_cents: 160) }

      it "returns 0" do
        expect(invoice.creditable_amount_cents).to eq(0)
      end
    end
  end

  describe "#refundable_amount_cents" do
    let(:invoice) do
      create(
        :invoice,
        version_number:,
        status:,
        payment_status:,
        prepaid_credit_amount_cents:,
        total_paid_amount_cents:,
        total_amount_cents: 1000
      )
    end

    let(:available_to_credit_amount_cents) { 1000 }
    let(:prepaid_credit_amount_cents) { 200 }
    let(:total_paid_amount_cents) { 900 }

    before do
      allow(invoice).to receive(:available_to_credit_amount_cents).and_return(available_to_credit_amount_cents)
      create(:payment, payable: invoice, amount_cents: 900, status: :succeeded, payable_payment_status: :succeeded)
    end

    context "when version_number is less than CREDIT_NOTES_MIN_VERSION" do
      let(:version_number) { 1 }
      let(:status) { :finalized }
      let(:payment_status) { :succeeded }

      it "returns 0" do
        expect(invoice.refundable_amount_cents).to eq(0)
      end
    end

    context "when invoice is a draft" do
      let(:version_number) { 2 }
      let(:status) { :draft }
      let(:payment_status) { :succeeded }

      it "returns 0" do
        expect(invoice.refundable_amount_cents).to eq(0)
      end
    end

    context "when payment is not succeeded" do
      let(:version_number) { 2 }
      let(:status) { :finalized }
      let(:payment_status) { :pending }

      context "when total amount is equal to paid amount" do
        let(:total_paid_amount_cents) { 1000 }

        it "returns the correct refundable amount" do
          expect(invoice.refundable_amount_cents).to eq(0)
        end
      end

      context "when total amount is not equal to paid amount" do
        it "returns the correct refundable amount" do
          expect(invoice.refundable_amount_cents).to eq(900)
        end
      end
    end

    context "when all conditions are met" do
      let(:version_number) { 2 }
      let(:status) { :finalized }
      let(:payment_status) { :succeeded }

      it "returns the correct refundable amount" do
        expect(invoice.refundable_amount_cents).to eq(900)
      end
    end

    context "when invoice is a credit" do
      let(:customer) { create(:customer, organization:) }
      let(:wallet) { create(:wallet, customer:, balance_cents: 500, traceable: false) }
      let(:inbound_wallet_transaction) do
        create(:wallet_transaction,
          wallet:,
          organization:,
          transaction_type: :inbound,
          transaction_status: :purchased,
          status: :settled,
          amount: 10,
          credit_amount: 10,
          remaining_amount_cents: 300)
      end
      let(:invoice) do
        create(
          :invoice,
          :credit,
          organization:,
          customer:,
          version_number: 2,
          status: :finalized,
          payment_status: :succeeded,
          prepaid_credit_amount_cents: 200,
          total_paid_amount_cents: 900
        )
      end

      before do
        create(:fee, invoice:, fee_type: :credit, invoiceable: inbound_wallet_transaction)
        create(:payment, payable: invoice, amount_cents: 900, status: :succeeded, payable_payment_status: :succeeded)
      end

      context "when wallet is not traceable" do
        it "returns the minimum of refundable amount and wallet balance" do
          expect(invoice.refundable_amount_cents).to eq(500)
        end
      end

      context "when wallet is traceable" do
        let(:wallet) { create(:wallet, customer:, balance_cents: 500, traceable: true) }

        it "returns the minimum of refundable amount and inbound transaction remaining amount" do
          expect(invoice.refundable_amount_cents).to eq(300)
        end

        context "when remaining amount is higher than paid amount" do
          let(:inbound_wallet_transaction) do
            create(:wallet_transaction,
              wallet:,
              organization:,
              transaction_type: :inbound,
              transaction_status: :purchased,
              status: :settled,
              amount: 10,
              credit_amount: 10,
              remaining_amount_cents: 1000)
          end

          it "returns the paid amount" do
            expect(invoice.refundable_amount_cents).to eq(900)
          end
        end

        context "when inbound transaction has nil remaining amount" do
          let(:inbound_wallet_transaction) do
            create(:wallet_transaction,
              wallet:,
              organization:,
              transaction_type: :inbound,
              transaction_status: :purchased,
              status: :settled,
              amount: 10,
              credit_amount: 10,
              remaining_amount_cents: nil)
          end

          it "returns 0" do
            expect(invoice.refundable_amount_cents).to eq(0)
          end
        end
      end

      context "when wallet is terminated" do
        let(:wallet) { create(:wallet, customer:, balance_cents: 500, traceable: true, status: :terminated) }

        it "returns 0" do
          expect(invoice.refundable_amount_cents).to eq(0)
        end
      end

      context "when payment is pending" do
        let(:invoice) { create(:invoice, :credit, version_number: 2, status: :finalized, payment_status: :pending, prepaid_credit_amount_cents: 200) }

        it "returns zero" do
          expect(invoice.refundable_amount_cents).to eq(0)
        end
      end
    end

    context "when invoice is a credit purchase" do
      # A fresh instance escapes the outer available_to_credit_amount_cents stub.
      subject(:refundable_amount_cents) { described_class.find(invoice.id).refundable_amount_cents }

      let(:invoice) do
        create(:invoice, :credit_purchase, version_number: 2, status: :finalized, payment_status: :succeeded, fees_amount_cents: 1000,
          sub_total_including_taxes_amount_cents: 1000, total_amount_cents: 1000, total_paid_amount_cents: 400)
      end

      before { create(:credit_purchase_fee, invoice:, amount_cents: 1000, precise_amount_cents: 1000) }

      it "returns 0" do
        expect(refundable_amount_cents).to eq(0)
      end
    end
  end

  describe "#refunded_amount_cents" do
    let(:invoice) { create(:invoice) }

    context "when there are no credit notes" do
      it "returns 0" do
        expect(invoice.refunded_amount_cents).to eq(0)
      end
    end

    context "when there are credit notes" do
      before do
        create(:credit_note, invoice:, refund_amount_cents: 100)
        create(:credit_note, invoice:, refund_amount_cents: 200)
      end

      it "sums all the credit notes refund_amount_cents" do
        expect(invoice.refunded_amount_cents).to eq(300)
      end
    end

    context "when the value is cached by a preloader" do
      before do
        invoice.aggregation_cache[:refunded_amount_cents] = 100
      end

      it "returns the cached value" do
        expect(invoice.refunded_amount_cents).to eq(100)
      end
    end
  end

  describe "#offset_amount_cents" do
    let(:invoice) { create(:invoice) }

    it "returns 0 when no credit notes" do
      expect(invoice.offset_amount_cents).to eq(0)
    end

    it "sums offset amounts from finalized credit notes" do
      create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 300)
      create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 150)
      expect(invoice.offset_amount_cents).to eq(450)
    end

    it "excludes draft credit notes" do
      create(:credit_note, invoice:, status: :draft, offset_amount_cents: 200)
      create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 400)
      expect(invoice.offset_amount_cents).to eq(400)
    end

    context "when the value is cached by a preloader" do
      before do
        invoice.aggregation_cache[:offset_amount_cents] = 100
      end

      it "returns the cached value" do
        expect(invoice.offset_amount_cents).to eq(100)
      end
    end
  end

  describe "#total_due_amount_cents" do
    let(:invoice) { create(:invoice, total_amount_cents: 1000, total_paid_amount_cents: 300) }

    it "returns total minus paid amount" do
      expect(invoice.total_due_amount_cents).to eq(700)
    end

    it "returns the total due as money in the invoice currency" do
      expect(invoice.total_due_amount).to eq(Money.new(700, invoice.currency))
    end

    it "returns 0 when invoice is voided" do
      invoice.update!(status: :voided)
      expect(invoice.total_due_amount_cents).to eq(0)
    end

    it "deducts offset amount from total due" do
      create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 200)
      expect(invoice.total_due_amount_cents).to eq(500) # 1000 - 300 - 200
    end

    it "returns 0 when fully settled" do
      invoice.update!(total_paid_amount_cents: 600)
      create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 400)
      expect(invoice.total_due_amount_cents).to eq(0) # 1000 - 600 - 400
    end
  end

  describe "#total_settled_amount_cents" do
    let(:invoice) { create(:invoice, total_amount_cents: 1000, total_paid_amount_cents: 600) }

    it "returns only the paid amount when no offsets" do
      expect(invoice.total_settled_amount_cents).to eq(600)
    end

    it "returns sum of paid and offset amounts" do
      create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 250)
      expect(invoice.total_settled_amount_cents).to eq(850) # 600 + 250
    end

    it "returns full settlement amount when fully settled" do
      invoice.update!(total_paid_amount_cents: 700)
      create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 300)
      expect(invoice.total_settled_amount_cents).to eq(1000) # 700 + 300
    end
  end

  describe "#offsettable_amount_cents" do
    context "with credit invoices" do
      it "returns full amount for pending payments" do
        invoice = create(:invoice, invoice_type: :credit, payment_status: :pending, total_amount_cents: 1000)
        expect(invoice.offsettable_amount_cents).to eq(1000)
      end

      it "returns full amount for failed payments" do
        invoice = create(:invoice, invoice_type: :credit, payment_status: :failed, total_amount_cents: 1000)
        expect(invoice.offsettable_amount_cents).to eq(1000)
      end

      it "returns 0 for succeeded payments when fully paid" do
        invoice = create(:invoice, invoice_type: :credit, payment_status: :succeeded,
          total_amount_cents: 1000, total_paid_amount_cents: 1000)
        allow(invoice).to receive(:creditable_amount_cents).and_return(800)
        expect(invoice.offsettable_amount_cents).to eq(0) # total_due is 0
      end

      it "returns 0 when failed but fully offsetted by credit note" do
        invoice = create(:invoice, invoice_type: :credit, payment_status: :failed,
          total_amount_cents: 1000, total_paid_amount_cents: 0)
        create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 1000)
        expect(invoice.offsettable_amount_cents).to eq(0)
      end
    end

    context "with regular invoices" do
      it "returns minimum of total_due and creditable amounts" do
        invoice = create(:invoice, invoice_type: :subscription, total_amount_cents: 1000, total_paid_amount_cents: 300)
        allow(invoice).to receive(:creditable_amount_cents).and_return(900)
        expect(invoice.offsettable_amount_cents).to eq(700) # min(700, 900)
      end

      it "returns creditable amount when less than total due" do
        invoice = create(:invoice, invoice_type: :subscription, total_amount_cents: 1000, total_paid_amount_cents: 300)
        allow(invoice).to receive(:creditable_amount_cents).and_return(500)
        expect(invoice.offsettable_amount_cents).to eq(500) # min(700, 500)
      end

      it "calculates based on remaining due after offsets" do
        invoice = create(:invoice, invoice_type: :subscription, total_amount_cents: 1000, total_paid_amount_cents: 200)
        create(:credit_note, invoice:, status: :finalized, offset_amount_cents: 300)
        allow(invoice).to receive(:creditable_amount_cents).and_return(700)
        # total_due = 1000 - 200 - 300 = 500, creditable = 700, min(500, 700) = 500
        expect(invoice.offsettable_amount_cents).to eq(500)
      end
    end

    context "with credit purchase invoices" do
      let(:invoice) do
        create(:invoice, :credit_purchase, status: :finalized, payment_status: :succeeded, fees_amount_cents: 1000,
          sub_total_including_taxes_amount_cents: 1000, total_amount_cents: 1000, total_paid_amount_cents: 400)
      end

      before { create(:credit_purchase_fee, invoice:, amount_cents: 1000, precise_amount_cents: 1000) }

      it "returns 0" do
        expect(invoice.offsettable_amount_cents).to eq(0)
      end
    end
  end

  describe "#prepaid_credit_fee" do
    let(:invoice) { create(:invoice, :credit) }
    let(:fee) { create(:fee, fee_type: :credit, invoice:) }

    before { fee }

    it "returns the first fee of the invoice" do
      expect(invoice.prepaid_credit_fee).to eq(fee)
    end
  end

  describe "#associated_active_wallet" do
    context "when invoice is not a credit" do
      let(:wallet) { create(:wallet) }

      before { wallet }

      it "returns nil" do
        expect(invoice.associated_active_wallet).to be_nil
      end
    end

    context "when customer has no active wallet" do
      let(:invoice) { create :invoice, invoice_type: :credit }
      let(:wallet) { create :wallet, status: :terminated }
      let(:wallet_transaction) { create :wallet_transaction, wallet: wallet }
      let(:fee) { create :fee, fee_type: :credit, invoice:, invoiceable: wallet_transaction }

      before { fee }

      it "returns nil" do
        expect(invoice.associated_active_wallet).to be_nil
      end
    end

    context "when customer has an active wallet that is not associated with this invoice" do
      let(:wallet) { create(:wallet, customer: invoice.customer) }

      it "returns nil" do
        expect(invoice.associated_active_wallet).to be_nil
      end
    end

    context "when there is a wallet associated with this credit invoice" do
      let(:wallet) { create(:wallet, customer: invoice.customer) }
      let(:wallet_transaction) { create(:wallet_transaction, wallet: wallet) }
      let(:fee) { create(:fee, fee_type: :credit, invoice:, invoiceable: wallet_transaction) }
      let(:invoice) { create(:invoice, :credit, version_number: 2, status: :finalized, payment_status: :succeeded) }

      before { fee }

      it "returns the wallet" do
        expect(invoice.associated_active_wallet).to eq(wallet)
      end

      context "when wallet is not active" do
        let(:wallet) { create(:wallet, customer: invoice.customer, status: :terminated) }

        it "returns nil" do
          expect(invoice.associated_active_wallet).to be_nil
        end
      end
    end
  end

  describe "#all_charges_have_fees?" do
    let(:invoice) { create(:invoice, :subscription, subscriptions: [subscription]) }
    let(:plan) { create(:plan) }
    let(:subscription) { create(:subscription, plan:) }

    let(:charge1) { create(:standard_charge, plan:) }
    let(:charge2) { create(:standard_charge, plan:) }

    before do
      create(:charge_fee, charge: charge1, invoice:)
      charge2
    end

    it { expect(invoice).not_to be_all_charges_have_fees }

    context "when all charges have fees" do
      before { create(:charge_fee, charge: charge2, invoice:) }

      it { expect(invoice).to be_all_charges_have_fees }
    end

    context "with filters" do
      let(:charge_filter) { create(:charge_filter, charge: charge1) }

      before do
        create(:charge_fee, charge: charge2, invoice:)
        charge_filter
      end

      it { expect(invoice).not_to be_all_charges_have_fees }

      context "when filters have fees" do
        before { create(:charge_fee, charge: charge1, charge_filter:, invoice:) }

        it { expect(invoice).to be_all_charges_have_fees }
      end
    end
  end

  describe "#all_fixed_charges_have_fees?" do
    let(:invoice) { create(:invoice, :subscription, subscriptions: [subscription]) }
    let(:plan) { create(:plan) }
    let(:subscription) { create(:subscription, plan:) }
    let(:fixed_charge1) { create(:fixed_charge, plan:) }
    let(:fixed_charge2) { create(:fixed_charge, plan:) }

    before do
      create(:fixed_charge_fee, fixed_charge: fixed_charge1, invoice:, subscription:)
      fixed_charge2
    end

    it { expect(invoice).not_to be_all_fixed_charges_have_fees }

    context "when all fixed charges have fees" do
      before do
        create(:fixed_charge_fee, fixed_charge: fixed_charge2, invoice:, subscription:)
      end

      it { expect(invoice).to be_all_fixed_charges_have_fees }

      context "when the invoice includes another subscription on the same plan" do
        let(:other_subscription) { create(:subscription, plan:, customer: subscription.customer) }
        let(:invoice) { create(:invoice, :subscription, subscriptions: [subscription, other_subscription]) }

        it { expect(invoice).not_to be_all_fixed_charges_have_fees }

        context "when both subscriptions have fees for each fixed charge" do
          before do
            [fixed_charge1, fixed_charge2].each do |fixed_charge|
              create(:fixed_charge_fee, fixed_charge:, invoice:, subscription: other_subscription)
            end
          end

          it { expect(invoice).to be_all_fixed_charges_have_fees }
        end
      end
    end

    context "without subscription" do
      let(:invoice) { create(:invoice) }

      it { expect(invoice).to be_all_fixed_charges_have_fees }
    end
  end

  describe "should_apply_provider_tax?" do
    subject { invoice.should_apply_provider_tax? }

    let(:invoice) { create(:invoice, :subscription, subscriptions: [subscription]) }
    let(:plan) { create(:plan) }
    let(:subscription) { create(:subscription, plan:) }
    let(:charge) { create(:standard_charge, plan:) }

    before { charge_fee }

    context "when there are fees with non zero amount" do
      let(:charge_fee) { create(:charge_fee, charge:, invoice:, amount: 100) }

      it { expect(subject).to be true }
    end

    context "when there are no fees" do
      let(:charge_fee) { nil }

      it { expect(subject).to be false }
    end

    context "when fees amount is zero with skip configuration" do
      let(:charge_fee) { create(:charge_fee, charge:, invoice:, amount: 0) }

      before do
        invoice.customer.update!(finalize_zero_amount_invoice: "skip")
      end

      it { expect(subject).to be false }
    end

    context "when fees amount is zero with finalize configuration" do
      let(:charge_fee) { create(:charge_fee, charge:, invoice:, amount: 0) }

      before do
        invoice.customer.update!(finalize_zero_amount_invoice: "finalize")
      end

      it { expect(subject).to be true }
    end
  end

  describe "#tax_integration_customer" do
    subject(:method_call) { invoice.tax_integration_customer }

    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, customer:, organization:) }

    context "without tax connection" do
      before { create(:netsuite_customer, customer:) }

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "with multi_connection, without a snapshot" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

      before { create(:anrok_customer, customer:) }

      it "returns nil rather than the customer default" do
        expect(method_call).to be_nil
      end
    end

    context "without multi_connection" do
      let(:anrok_customer) { create(:anrok_customer, customer:, is_default: false) }

      before do
        anrok_customer
        create(:invoice_connection, invoice:, category: :tax, payment_provider_customer: nil, integration_customer: nil)
      end

      it "returns the customer's tax connection, ignoring the default and the snapshot" do
        expect(method_call).to eq(anrok_customer)
      end
    end

    context "without multi_connection, for a previewed customer" do
      let(:customer) { build(:customer, organization:) }
      let(:invoice) { build(:invoice, customer:, organization:) }
      # As Invoices::PreviewContextService builds it: never saved.
      let(:anrok_customer) do
        customer.build_anrok_customer(integration: build(:anrok_integration, organization:))
      end

      before { anrok_customer }

      it "returns the tax link it holds in memory" do
        expect(method_call).to eq(anrok_customer)
      end
    end

    context "with a snapshot" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:anrok_customer) { create(:anrok_customer, customer:) }
      let(:avalara_customer) { build(:avalara_customer, customer:, is_default: false).tap { it.save!(validate: false) } }

      before do
        anrok_customer
        create(:invoice_connection, invoice:, category: :tax, payment_provider_customer: nil, integration_customer:)
      end

      context "when the snapshot is a connection" do
        let(:integration_customer) { avalara_customer }

        it "returns the snapshotted connection rather than the customer default" do
          expect(method_call).to eq(avalara_customer)
        end
      end

      context "when the snapshot skipped the tax connection" do
        let(:integration_customer) { nil }

        it "returns nil" do
          expect(method_call).to be_nil
        end
      end
    end
  end

  describe "#allow_manual_payment?" do
    subject { invoice.allow_manual_payment? }

    let(:invoice) { create(:invoice, status:) }

    context "when invoice is in statuses that allow manual payment" do
      let(:status) { Invoice::MANUALLY_PAYABLE_INVOICE_STATUS.sample }

      it { expect(subject).to be true }
    end

    context "when invoice is in statuses that do not allow manual payment" do
      let(:status) { (Invoice::STATUS.keys - Invoice::MANUALLY_PAYABLE_INVOICE_STATUS).sample }

      it { expect(subject).to be false }
    end
  end

  describe "#expected_finalization_date" do
    subject { invoice.expected_finalization_date }

    let(:invoice) { build(:invoice, issuing_date: Time.current, expected_finalization_date:) }

    context "when expected_finalization_date is present" do
      let(:expected_finalization_date) { Time.current.to_date + 1.day }

      it "returns expected_finalization_date value" do
        expect(subject).to eq(expected_finalization_date)
      end
    end

    context "when expected_finalization_date is blank" do
      let(:expected_finalization_date) { nil }

      it "returns issuing_date value" do
        expect(subject).to eq(invoice.issuing_date)
      end
    end
  end

  describe "#assign_finalization_dates" do
    subject(:assign_dates) do
      # 2026-03-11T05:00Z is 2026-03-10T22:00 in Los Angeles (UTC-7)
      travel_to(Time.utc(2026, 3, 11, 5)) { invoice.assign_finalization_dates }
    end

    let(:invoice) do
      create(:invoice, organization:, customer:, issuing_date: Date.new(2026, 3, 1),
        payment_due_date: Date.new(2026, 3, 1), payment_term: {term_type: "net", days: 30}, net_payment_term: 30)
    end
    let(:customer) do
      create(:customer, organization:, timezone: "America/Los_Angeles", subscription_invoice_issuing_date_adjustment:)
    end
    let(:subscription_invoice_issuing_date_adjustment) { "align_with_finalization_date" }

    it "issues the invoice on the customer's day and computes the due date from it" do
      assign_dates

      expect(invoice).to have_attributes(
        issuing_date: Date.new(2026, 3, 10),
        payment_due_date: Date.new(2026, 4, 9) # 2026-03-10 + net 30 days
      )
    end

    it "does not save the invoice" do
      assign_dates

      expect(invoice).to have_changes_to_save
      expect(invoice.reload).to have_attributes(
        issuing_date: Date.new(2026, 3, 1),
        payment_due_date: Date.new(2026, 3, 1)
      )
    end

    context "when a recurring invoice keeps its anchor date" do
      let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }

      before { create(:invoice_subscription, organization:, invoice:, recurring: true) }

      it "keeps the issuing date and computes the due date from it" do
        assign_dates

        expect(invoice).to have_attributes(
          issuing_date: Date.new(2026, 3, 1),
          payment_due_date: Date.new(2026, 3, 31) # 2026-03-01 + net 30 days
        )
      end
    end

    context "when a recurring contract invoice was created in another timezone than the customer's" do
      subject(:assign_dates) { travel_to(Time.utc(2026, 2, 4, 12)) { invoice.assign_finalization_dates } }

      let(:invoice) do
        create(:invoice, :pending, organization:, customer:, invoice_type: :contract, timezone: "America/Los_Angeles",
          issuing_date: Date.new(2026, 1, 31), payment_due_date: Date.new(2026, 3, 2),
          payment_term: {term_type: "net", days: 30}, net_payment_term: 30)
      end
      let(:customer) do
        create(:customer, organization:, timezone: "UTC", subscription_invoice_issuing_date_adjustment: "keep_anchor")
      end
      let(:contract) { create(:contract, organization:, customer:) }

      before do
        # Both instants are on 2026-02-01 in Los Angeles (UTC-8): 00:00 and 18:00
        create(:billing_operation, organization:, invoice:, reason: :periodic_continuation,
          contract_rate_card: create(:contract_rate_card, organization:, contract:),
          billing_at: Time.utc(2026, 2, 1, 8), target_cycle_started_at: Time.utc(2026, 2, 1, 8),
          processed_at: Time.utc(2026, 2, 2, 2))
      end

      it "issues the invoice on the processing day in the invoice's timezone" do
        assign_dates

        expect(invoice).to have_attributes(
          issuing_date: Date.new(2026, 2, 1),
          payment_due_date: Date.new(2026, 3, 3) # 2026-02-01 + net 30 days
        )
      end
    end
  end

  describe "#payment_term_label" do
    it "labels the snapshotted term against the invoice issuing date" do
      invoice = build(
        :invoice,
        issuing_date: Date.new(2026, 7, 15),
        payment_term: {"term_type" => "day_of_month", "day_of_month" => 10, "month_offset" => 0},
        net_payment_term: nil
      )

      expect(invoice.payment_term_label).to eq("Due on the 10 of the following month")
    end
  end

  describe "#snapshotted_payment_term" do
    it "builds a term from the jsonb snapshot when present" do
      invoice = build(:invoice, payment_term: {"term_type" => "end_of_month"}, net_payment_term: nil)

      term = invoice.snapshotted_payment_term

      expect(term.term_type).to eq("end_of_month")
    end

    it "derives a net term from the integer alias for pre-feature invoices" do
      invoice = build(:invoice, payment_term: nil, net_payment_term: 30)

      term = invoice.snapshotted_payment_term

      expect(term.term_type).to eq("net")
      expect(term.days).to eq(30)
    end

    it "derives a net-0 term from a pre-feature invoice with the default alias" do
      invoice = build(:invoice, payment_term: nil, net_payment_term: 0)

      expect(invoice.snapshotted_payment_term.to_h).to eq("term_type" => "net", "days" => 0)
    end
  end
end
