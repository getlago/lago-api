# frozen_string_literal: true

require "rails_helper"

RSpec.describe V2::Invoices::PaymentUrlSerializer do
  subject(:serializer) { described_class.new(described_class::PaymentUrl.new(invoice:, url: "https://example.com"), root_name: "payment_url") }

  let(:customer) { create(:customer, payment_provider: "stripe") }
  let(:invoice) { create(:invoice, customer:, invoice_type: :contract) }

  it "serializes the payment details" do
    expect(JSON.parse(serializer.to_json)["payment_url"]).to eq(
      "lago_customer_id" => customer.id,
      "external_customer_id" => customer.external_id,
      "payment_provider" => "stripe",
      "lago_invoice_id" => invoice.id,
      "payment_url" => "https://example.com"
    )
  end

  context "when the invoice snapshotted a payment connection other than the customer's provider" do
    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_1") }
    let(:gocardless_provider) { create(:gocardless_provider, organization:, code: "gocardless_1") }
    let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :contract) }

    before do
      gocardless_customer = create(:gocardless_customer, customer:, payment_provider: gocardless_provider)
      create(:invoice_connection, invoice: invoice, category: :payment, payment_provider_customer: gocardless_customer)
    end

    it "names the provider of the snapshot" do
      result = JSON.parse(serializer.to_json)

      expect(result["payment_url"]).to eq(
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

        expect(result["payment_url"]).to eq(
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
