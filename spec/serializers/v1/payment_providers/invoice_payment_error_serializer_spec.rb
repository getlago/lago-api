# frozen_string_literal: true

require "rails_helper"

RSpec.describe ::V1::PaymentProviders::InvoicePaymentErrorSerializer do
  subject(:serializer) { described_class.new(invoice, options) }

  let(:invoice) { create(:invoice) }
  let(:options) do
    {
      "provider_customer_id" => "customer",
      "provider_error" => {
        "error_message" => "message",
        "error_code" => "code"
      }
    }.with_indifferent_access
  end

  it "serializes the object" do
    result = JSON.parse(serializer.to_json)

    expect(result["data"]["lago_invoice_id"]).to eq(invoice.id)
    expect(result["data"]["lago_customer_id"]).to eq(invoice.customer.id)
    expect(result["data"]["external_customer_id"]).to eq(invoice.customer.external_id)
    expect(result["data"]["provider_customer_id"]).to eq(options[:provider_customer_id])
    expect(result["data"]["payment_provider"]).to eq(invoice.customer.payment_provider)
    expect(result["data"]["payment_provider_code"]).to eq(invoice.customer.payment_provider_code)
    expect(result["data"]["provider_error"]).to eq(options[:provider_error])
  end

  context "when the invoice snapshotted a payment connection other than the customer's provider" do
    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_1") }
    let(:invoice) { create(:invoice, customer:, organization: customer.organization) }
    let(:gocardless_provider) { create(:gocardless_provider, organization: customer.organization, code: "gocardless_1") }

    before do
      gocardless_customer = create(:gocardless_customer, customer:, payment_provider: gocardless_provider)
      create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: gocardless_customer)
    end

    it "names the provider of the snapshot" do
      result = JSON.parse(serializer.to_json)

      expect(result["data"]).to eq(
        "lago_invoice_id" => invoice.id,
        "lago_customer_id" => customer.id,
        "external_customer_id" => customer.external_id,
        "provider_customer_id" => "customer",
        "payment_provider" => "gocardless",
        "payment_provider_code" => "gocardless_1",
        "provider_error" => {"error_message" => "message", "error_code" => "code"},
        "error_details" => nil
      )
    end

    context "when multi_connection is disabled" do
      let(:organization) { create(:organization) }

      it "names the customer's provider" do
        result = JSON.parse(serializer.to_json)

        expect(result["data"]).to eq(
          "lago_invoice_id" => invoice.id,
          "lago_customer_id" => customer.id,
          "external_customer_id" => customer.external_id,
          "provider_customer_id" => "customer",
          "payment_provider" => "stripe",
          "payment_provider_code" => "stripe_1",
          "provider_error" => {"error_message" => "message", "error_code" => "code"},
          "error_details" => nil
        )
      end
    end
  end
end
