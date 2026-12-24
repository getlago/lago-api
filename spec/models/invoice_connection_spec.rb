# frozen_string_literal: true

require "rails_helper"

RSpec.describe InvoiceConnection do
  subject(:invoice_connection) { build(:invoice_connection) }

  describe "enums" do
    it do
      expect(invoice_connection).to define_enum_for(:category)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(payment: "payment", tax: "tax", accounting: "accounting", crm: "crm")
    end
  end

  describe "associations" do
    it do
      expect(invoice_connection).to belong_to(:organization)
      expect(invoice_connection).to belong_to(:invoice)
      expect(invoice_connection).to belong_to(:payment_provider_customer)
        .optional
        .class_name("PaymentProviderCustomers::BaseCustomer")
      expect(invoice_connection).to belong_to(:integration_customer)
        .optional
        .class_name("IntegrationCustomers::BaseCustomer")
    end
  end

  describe "#connection" do
    subject(:invoice_connection) do
      build(:invoice_connection, category:, payment_provider_customer:, integration_customer:)
    end

    let(:payment_provider_customer) { build(:stripe_customer) }
    let(:integration_customer) { build(:netsuite_customer) }

    context "with the payment category" do
      let(:category) { "payment" }

      it "returns the payment provider customer" do
        expect(invoice_connection.connection).to eq(payment_provider_customer)
      end
    end

    %w[tax accounting crm].each do |integration_category|
      context "with the #{integration_category} category" do
        let(:category) { integration_category }

        it "returns the integration customer" do
          expect(invoice_connection.connection).to eq(integration_customer)
        end
      end
    end

    context "when the category was skipped" do
      let(:category) { "payment" }
      let(:payment_provider_customer) { nil }

      it "returns nil" do
        expect(invoice_connection.connection).to be_nil
      end
    end
  end
end
