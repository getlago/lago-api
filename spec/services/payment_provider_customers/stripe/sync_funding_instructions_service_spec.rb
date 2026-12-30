# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::Stripe::SyncFundingInstructionsService do
  subject(:sync_funding_service) { described_class.new(stripe_customer) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer, refind: true) { create(:customer, organization:, currency: "USD") }
  let(:provider_customer_id) { "cus_Rw5Qso78STEap3" }
  let(:stripe_customer) {
    create(:stripe_customer, customer:, provider_payment_methods:,
      provider_customer_id:, payment_provider:)
  }
  let(:payment_provider) { create(:stripe_provider, organization:) }
  let(:provider_payment_methods) { %w[customer_balance] }

  describe "#call" do
    context "when customer is not eligible" do
      let(:provider_payment_methods) { %w[card] }

      before do
        allow(::Stripe::Customer).to receive(:create_funding_instructions)
      end

      it "does not fetch Stripe funding instructions" do
        sync_funding_service.call
        expect(::Stripe::Customer).not_to have_received(:create_funding_instructions)
      end
    end

    context "when customer is eligible and everything is valid and section does not yet exist" do
      let(:bank_transfer_data) { instance_double("BankTransfer", to_hash: {some: "details"}) }
      let(:funding_instructions) { instance_double("FundingInstructions", bank_transfer: bank_transfer_data) }

      let(:formatter_service_result) { instance_double("FormatterResult", details: "formatted bank details") }
      let(:invoice_custom_section) { create(:invoice_custom_section, organization:) }

      before do
        allow(::Stripe::Customer).to receive(:create_funding_instructions).and_return(funding_instructions)
        allow(InvoiceCustomSections::FundingInstructionsFormatterService).to receive(:call)
          .and_return(formatter_service_result)
        allow(InvoiceCustomSections::CreateService).to receive(:call)
          .and_return(instance_double("CreateResult", invoice_custom_section: invoice_custom_section))
        allow(Customers::ManageInvoiceCustomSectionsService).to receive(:call)
        allow(payment_provider).to receive(:secret_key).and_return("sk_test_123")
      end

      it "creates the section and returns success" do
        result = sync_funding_service.call

        expect(result).to be_success
        expect(::Stripe::Customer).to have_received(:create_funding_instructions)
        expect(InvoiceCustomSections::FundingInstructionsFormatterService).to have_received(:call)
        expect(InvoiceCustomSections::CreateService).to have_received(:call)
        expect(Customers::ManageInvoiceCustomSectionsService).to have_received(:call)
      end
    end

    context "when the organization already has the section and the customer is not attached to it" do
      let(:funding_instructions) { instance_double("FundingInstructions", bank_transfer: instance_double("BankTransfer", to_hash: {})) }
      let(:existing_section) do
        create(:invoice_custom_section, :system_generated, organization:, code: "funding_instructions_#{customer.id}")
      end

      before do
        existing_section
        allow(::Stripe::Customer).to receive(:create_funding_instructions).and_return(funding_instructions)
        allow(payment_provider).to receive(:secret_key).and_return("sk_test_123")
      end

      it "attaches the existing section without creating a new one" do
        result = nil

        expect { result = sync_funding_service.call }.not_to change(InvoiceCustomSection, :count)
        expect(result).to be_success
        expect(Customer.find(customer.id).system_generated_invoice_custom_sections).to eq([existing_section])
      end
    end

    context "when customer_balance is removed during the Stripe call" do
      let(:funding_instructions) { instance_double("FundingInstructions", bank_transfer: instance_double("BankTransfer", to_hash: {})) }
      let(:existing_section) do
        create(:invoice_custom_section, :system_generated, organization:, code: "funding_instructions_#{customer.id}")
      end

      before do
        existing_section
        allow(payment_provider).to receive(:secret_key).and_return("sk_test_123")
        allow(::Stripe::Customer).to receive(:create_funding_instructions) do
          PaymentProviderCustomers::StripeCustomer.find(stripe_customer.id).update!(provider_payment_methods: %w[sepa_debit card])
          funding_instructions
        end
        allow(Customers::LockService).to receive(:call!).and_call_original
      end

      it "does not attach the section" do
        result = sync_funding_service.call

        expect(result).to be_success
        expect(Customer.find(customer.id).system_generated_invoice_custom_sections).to be_empty
        expect(Customers::LockService).to have_received(:call!).with(customer:, scope: :funding_instructions)
      end
    end

    context "when customer country is unsupported but billing entity country is supported" do
      let(:billing_entity) { create(:billing_entity, organization:, country: "IE") }
      let(:customer) { create(:customer, organization:, currency: "EUR", country: "SE", billing_entity:) }
      let(:bank_transfer_data) { instance_double("BankTransfer", to_hash: {some: "details"}) }
      let(:funding_instructions) { instance_double("FundingInstructions", bank_transfer: bank_transfer_data) }
      let(:invoice_custom_section) { build_stubbed(:invoice_custom_section, organization:) }

      before do
        allow(::Stripe::Customer).to receive(:create_funding_instructions).and_return(funding_instructions)
        allow(InvoiceCustomSections::FundingInstructionsFormatterService).to receive(:call)
          .and_return(instance_double("FormatterResult", details: "formatted"))
        allow(InvoiceCustomSections::CreateService).to receive(:call)
          .and_return(instance_double("CreateResult", invoice_custom_section: invoice_custom_section))
        allow(Customers::ManageInvoiceCustomSectionsService).to receive(:call)
        allow(payment_provider).to receive(:secret_key).and_return("sk_test_123")
      end

      it "uses billing entity country" do
        sync_funding_service.call

        expect(::Stripe::Customer).to have_received(:create_funding_instructions).with(
          provider_customer_id,
          hash_including(
            bank_transfer: {
              type: "eu_bank_transfer",
              eu_bank_transfer: {country: "IE"}
            },
            currency: "eur",
            funding_type: "bank_transfer"
          ),
          {api_key: "sk_test_123"}
        )
      end
    end
  end

  describe ".supported_currency?" do
    it "accepts the currencies Stripe has a bank transfer for" do
      expect(%w[eur usd gbp jpy mxn].map { described_class.supported_currency?(it) }).to all(be(true))
      expect(described_class.supported_currency?("chf")).to be(false)
    end
  end

  describe ".eu_bank_transfer_country" do
    let(:eu_customer) { build(:customer, organization:, country: customer_country, billing_entity:) }
    let(:billing_entity) { build(:billing_entity, organization:, country: billing_entity_country) }
    let(:customer_country) { "fr" }
    let(:billing_entity_country) { "DE" }

    it "returns the customer country when it is supported" do
      expect(described_class.eu_bank_transfer_country(eu_customer)).to eq("FR")
    end

    context "when only the billing entity country is supported" do
      let(:customer_country) { "US" }

      it "returns the billing entity country" do
        expect(described_class.eu_bank_transfer_country(eu_customer)).to eq("DE")
      end
    end

    context "when neither country is supported" do
      let(:customer_country) { "US" }
      let(:billing_entity_country) { nil }

      it "returns nil" do
        expect(described_class.eu_bank_transfer_country(eu_customer)).to be_nil
      end
    end
  end

  describe ".section_code" do
    it "returns the funding instructions code of the customer" do
      expect(described_class.section_code(customer)).to eq("funding_instructions_#{customer.id}")
    end
  end
end
