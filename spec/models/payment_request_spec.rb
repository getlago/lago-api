# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequest do
  subject(:payment_request) do
    described_class.new(
      organization:,
      customer:,
      email: Faker::Internet.email,
      amount_cents: Faker::Number.number(digits: 5),
      amount_currency: Faker::Currency.code
    )
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }
  let(:payment) { create(:payment) }

  it_behaves_like "paper_trail traceable"

  it { is_expected.to have_many(:applied_invoices).class_name("PaymentRequest::AppliedInvoice") }
  it { is_expected.to have_many(:invoices).through(:applied_invoices) }
  it { is_expected.to have_many(:payments) }

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to belong_to(:customer) }
  it { is_expected.to belong_to(:dunning_campaign).optional }

  it do
    expect(subject)
      .to define_enum_for(:payment_status)
      .with_values(pending: 0, succeeded: 1, failed: 2)
      .with_prefix(:payment)
  end

  describe "constants" do
    it "defines the payment statuses" do
      expect(described_class::PAYMENT_STATUS).to eq(%i[pending succeeded failed])
    end
  end

  describe "monetization" do
    before do
      payment_request.amount_cents = 1_000
      payment_request.amount_currency = "EUR"
    end

    it "returns amount_cents as money" do
      expect(payment_request.amount).to eq(Money.new(1_000, "EUR"))
    end

    it "returns total_due_amount_cents as money in the payment request currency" do
      expect(payment_request.total_due_amount).to eq(Money.new(1_000, "EUR"))
    end

    context "when the payment succeeded" do
      before { payment_request.payment_status = :succeeded }

      it "returns a zero total due amount" do
        expect(payment_request.total_due_amount).to eq(Money.new(0, "EUR"))
      end
    end
  end

  describe "normalizations" do
    it "sanitizes email on assignment" do
      payment_request.email = " hello@some\u200Bthing\u2013other.com "
      expect(payment_request.email).to eq("hello@something-other.com")
    end
  end

  describe "Validations" do
    it "is valid with valid attributes" do
      expect(payment_request).to be_valid
    end

    it "is not valid without amount_cents" do
      payment_request.amount_cents = nil
      expect(payment_request).not_to be_valid
    end

    it "is not valid without amount_currency" do
      payment_request.amount_currency = nil
      expect(payment_request).not_to be_valid
    end
  end

  describe "#total_amount_cents" do
    it "aliases amount_cents" do
      expect(payment_request.total_amount_cents).to eq(payment_request.amount_cents)
    end
  end

  describe "#total_amount_cents=" do
    let(:amount_cents) { 19_999_55 }

    it "aliases amount_cents=" do
      payment_request.total_amount_cents = amount_cents
      expect(payment_request.amount_cents).to eq(amount_cents)
    end
  end

  describe "#currency" do
    it "aliases amount_currency" do
      expect(payment_request.currency).to eq(payment_request.amount_currency)
    end
  end

  describe "#invoice_ids" do
    let(:payment_request) { create(:payment_request, invoices:) }
    let(:invoices) { create_list(:invoice, 2, organization:) }

    it "returns a list with the applied invoice ids" do
      expect(payment_request.invoice_ids).to eq(invoices.map(&:id))
    end
  end

  describe "#accounting_integration_customer" do
    subject(:method_call) { payment_request.accounting_integration_customer }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:payment_request) { create(:payment_request, organization:, customer:, invoices:) }
    let(:invoices) { create_list(:invoice, 2, organization:, customer:) }
    let(:xero_customer) { create(:xero_customer, customer:) }
    let(:quickbooks_customer) { create(:quickbooks_customer, customer:, is_default: false) }

    context "without multi_connection" do
      before do
        xero_customer
        create(:invoice_connection, invoice: invoices.first, category: :accounting, payment_provider_customer: nil, integration_customer: nil)
      end

      it "returns the customer's accounting connection, ignoring the snapshots" do
        expect(method_call).to eq(xero_customer)
      end
    end

    context "with multi_connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

      context "when every invoice shares the same accounting connection" do
        before do
          xero_customer
          invoices.each do |invoice|
            create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: quickbooks_customer)
          end
        end

        it "returns that connection rather than the customer default" do
          expect(method_call).to eq(quickbooks_customer)
        end
      end

      context "when the invoices use different accounting connections" do
        before do
          xero_customer
          create(:invoice_connection, invoice: invoices.first, category: :accounting, payment_provider_customer: nil, integration_customer: quickbooks_customer)
        end

        it "returns nil" do
          expect(method_call).to be_nil
        end
      end
    end
  end

  describe "#subscription_payment_gated?" do
    it "returns false because a payment request settles finalized invoices" do
      expect(payment_request.subscription_payment_gated?).to eq(false)
    end
  end

  describe "payment connection" do
    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_us") }
    let(:payment_request) { create(:payment_request, organization:, customer:, invoices:) }
    let(:stripe_us) { create(:stripe_provider, organization:, code: "stripe_us") }
    let(:gocardless) { create(:gocardless_provider, organization:, code: "gocardless_eu") }
    let(:stripe_us_customer) { create(:stripe_customer, customer:, payment_provider: stripe_us) }
    let(:gocardless_customer) { create(:gocardless_customer, customer:, payment_provider: gocardless) }
    let(:first_invoice) { create(:invoice, organization:, customer:) }
    let(:second_invoice) { create(:invoice, organization:, customer:) }

    before do
      stripe_us_customer
      gocardless_customer
    end

    context "when the invoices have a snapshot" do
      let(:invoices) { [first_invoice, second_invoice] }

      before do
        create(:invoice_connection, invoice: first_invoice, category: :payment, payment_provider_customer: gocardless_customer)
        create(:invoice_connection, invoice: second_invoice, category: :payment, payment_provider_customer: gocardless_customer)
      end

      it "returns the connection of the invoices" do
        expect(payment_request.payment_provider_customer).to eq(gocardless_customer)
        expect(payment_request.payment_provider).to eq(gocardless)
        expect(payment_request.payment_provider_type).to eq("gocardless")
        expect(payment_request.payment_provider_code).to eq("gocardless_eu")
      end

      context "when multi_connection is disabled" do
        let(:organization) { create(:organization) }

        it "ignores the snapshots and returns the connection of the customer's payment provider" do
          expect(payment_request.payment_provider_customer).to eq(stripe_us_customer)
          expect(payment_request.payment_provider).to eq(stripe_us)
          expect(payment_request.payment_provider_type).to eq("stripe")
          expect(payment_request.payment_provider_code).to eq("stripe_us")
        end
      end
    end

    context "when the invoices have no snapshot" do
      let(:invoices) { [first_invoice] }
      let(:gocardless_customer) { create(:gocardless_customer, customer:, payment_provider: gocardless, is_default: true) }

      it "returns the customer's default connection" do
        expect(payment_request.payment_provider_customer).to eq(gocardless_customer)
        expect(payment_request.payment_provider).to eq(gocardless)
        expect(payment_request.payment_provider_type).to eq("gocardless")
        expect(payment_request.payment_provider_code).to eq("gocardless_eu")
      end
    end
  end

  describe "#increment_payment_attempts!" do
    let(:payment_request) { create :payment_request }

    it "updates payment_attempts attribute +1" do
      expect { payment_request.increment_payment_attempts! }
        .to change { payment_request.reload.payment_attempts }
        .by(1)
    end
  end
end
