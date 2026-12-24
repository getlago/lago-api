# frozen_string_literal: true

require "rails_helper"

RSpec.describe ::V1::PaymentProviders::CustomerCheckoutSerializer do
  subject(:serializer) { described_class.new(customer, options) }

  let(:customer) { create(:customer, payment_provider: "stripe", payment_provider_code: "stripe_us") }
  let(:options) { {"checkout_url" => "https://example.com"}.with_indifferent_access }

  it "serializes the customer's payment provider" do
    result = JSON.parse(serializer.to_json)

    expect(result["data"]).to eq(
      "lago_customer_id" => customer.id,
      "external_customer_id" => customer.external_id,
      "payment_provider" => "stripe",
      "payment_provider_code" => "stripe_us",
      "checkout_url" => "https://example.com"
    )
  end

  context "with the payment provider of a connection" do
    let(:gocardless_provider) { create(:gocardless_provider, organization: customer.organization, code: "gocardless_eu") }
    let(:options) do
      {"checkout_url" => "https://example.com", "payment_provider" => gocardless_provider}.with_indifferent_access
    end

    it "serializes the payment provider of the connection" do
      result = JSON.parse(serializer.to_json)

      expect(result["data"]).to eq(
        "lago_customer_id" => customer.id,
        "external_customer_id" => customer.external_id,
        "payment_provider" => "gocardless",
        "payment_provider_code" => "gocardless_eu",
        "checkout_url" => "https://example.com"
      )
    end
  end
end
