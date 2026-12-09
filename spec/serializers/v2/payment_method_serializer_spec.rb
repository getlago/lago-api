# frozen_string_literal: true

require "rails_helper"

RSpec.describe V2::PaymentMethodSerializer do
  subject(:result) { JSON.parse(described_class.new(payment_method, root_name: "payment_method").to_json)["payment_method"] }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:payment_method) { create(:payment_method, organization:, customer:, provider_method_id: "pm_123") }

  it "serializes the payment method" do
    expect(result).to eq(
      "lago_id" => payment_method.id,
      "lago_customer_id" => customer.id,
      "external_customer_id" => customer.external_id,
      "is_default" => true,
      "payment_provider_code" => payment_method.payment_provider.code,
      "payment_provider_name" => payment_method.payment_provider.name,
      "payment_provider_type" => payment_method.payment_provider_type,
      "provider_method_id" => "pm_123",
      "details" => {
        "type" => nil,
        "brand" => "Visa",
        "last4" => "9876",
        "expiration_month" => nil,
        "expiration_year" => nil
      },
      "created_at" => payment_method.created_at.iso8601,
      "updated_at" => payment_method.updated_at.iso8601,
      "deleted_at" => nil
    )
  end

  context "with card details stored by Stripe" do
    let(:payment_method) do
      create(
        :payment_method,
        organization:,
        customer:,
        details: {type: "card", brand: "mastercard", last4: "4444", expiration_month: 2, expiration_year: 2027}
      )
    end

    it "renders the expiry as strings" do
      expect(result["details"]).to eq(
        "type" => "card",
        "brand" => "mastercard",
        "last4" => "4444",
        "expiration_month" => "2",
        "expiration_year" => "2027"
      )
    end
  end

  context "with card details stored by Moneyhash" do
    let(:payment_method) do
      create(
        :payment_method,
        organization:,
        customer:,
        details: {
          type: "card",
          brand: "Visa",
          last4: "1111",
          expiration_month: "02",
          expiration_year: "26",
          card_holder_name: "Card Holder",
          issuer: "Bank"
        }
      )
    end

    it "renders the expiry as stored and leaves the holder name and issuer out" do
      expect(result["details"]).to eq(
        "type" => "card",
        "brand" => "Visa",
        "last4" => "1111",
        "expiration_month" => "02",
        "expiration_year" => "26"
      )
    end
  end

  context "without details, as on rows created before they were stored" do
    let(:payment_method) { create(:payment_method, organization:, customer:, details: {}) }

    it "renders every detail as null" do
      expect(result["details"]).to eq(
        "type" => nil,
        "brand" => nil,
        "last4" => nil,
        "expiration_month" => nil,
        "expiration_year" => nil
      )
    end
  end

  context "when the payment method is deleted" do
    before { payment_method.discard! }

    it "renders the deletion time" do
      expect(result["deleted_at"]).to eq(payment_method.deleted_at.iso8601)
    end
  end
end
