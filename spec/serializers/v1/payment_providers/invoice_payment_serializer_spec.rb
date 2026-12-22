# frozen_string_literal: true

require "rails_helper"

RSpec.describe ::V1::PaymentProviders::InvoicePaymentSerializer do
  subject(:serializer) { described_class.new(invoice, options) }

  let(:invoice) { create(:invoice) }
  let(:options) do
    {"payment_url" => "https://example.com"}.with_indifferent_access
  end

  it "serializes the object" do
    result = JSON.parse(serializer.to_json)

    expect(result["data"]["lago_customer_id"]).to eq(invoice.customer.id)
    expect(result["data"]["external_customer_id"]).to eq(invoice.customer.external_id)
    expect(result["data"]["payment_provider"]).to eq(invoice.customer.payment_provider)
    expect(result["data"]["lago_invoice_id"]).to eq(invoice.id)
    expect(result["data"]["payment_url"]).to eq("https://example.com")
  end

  context "when the invoice snapshotted a payment connection other than the customer's provider" do
    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_1") }
    let(:gocardless_provider) { create(:gocardless_provider, organization:, code: "gocardless_1") }
    let(:invoice) { create(:invoice, customer:, organization:) }

    before do
      gocardless_customer = create(:gocardless_customer, customer:, payment_provider: gocardless_provider)
      create(:invoice_connection, invoice: invoice, category: :payment, payment_provider_customer: gocardless_customer)
    end

    it "names the provider of the snapshot" do
      result = JSON.parse(serializer.to_json)

      expect(result["data"]).to eq(
        "lago_customer_id" => customer.id,
        "external_customer_id" => customer.external_id,
        "payment_provider" => "gocardless",
        "lago_invoice_id" => invoice.id,
        "payment_url" => "https://example.com"
      )
    end

    context "when multi_connection is disabled" do
      let(:organization) { create(:organization) }

      it "names the customer's provider" do
        result = JSON.parse(serializer.to_json)

        expect(result["data"]).to eq(
          "lago_customer_id" => customer.id,
          "external_customer_id" => customer.external_id,
          "payment_provider" => "stripe",
          "lago_invoice_id" => invoice.id,
          "payment_url" => "https://example.com"
        )
      end
    end
  end
end
