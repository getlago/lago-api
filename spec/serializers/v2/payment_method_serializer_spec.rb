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
      "details" => {"brand" => "Visa", "last4" => "9876"},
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
        details: {type: "card", brand: "american_express", last4: "0005", expiration_month: 2, expiration_year: 2027}
      )
    end

    it "zero-pads the integer month and renders the year as a string" do
      expect(result["details"]).to eq(
        "type" => "card",
        "brand" => "american_express",
        "last4" => "0005",
        "expiration_month" => "02", # stored 2
        "expiration_year" => "2027" # stored 2027
      )
    end
  end

  context "with card details stored by Moneyhash" do
    let(:payment_method) do
      create(
        :payment_method,
        organization:,
        customer:,
        # Moneyhash sends a null card type, which is compacted away before saving
        details: {
          brand: "Visa",
          last4: "0000",
          expiration_month: "02",
          expiration_year: "26",
          card_holder_name: "Card Holder",
          issuer: "Bank"
        }
      )
    end

    it "expands the year and leaves the holder name and issuer out" do
      expect(result["details"]).to eq(
        "brand" => "Visa",
        "last4" => "0000",
        "expiration_month" => "02",
        "expiration_year" => "2026" # stored "26"
      )
    end
  end

  context "with an unpadded string month and a four-digit string year" do
    let(:payment_method) do
      create(:payment_method, organization:, customer:, details: {expiration_month: "5", expiration_year: "2025"})
    end

    it "zero-pads the month and keeps the year" do
      expect(result["details"]).to eq(
        "expiration_month" => "05", # stored "5"
        "expiration_year" => "2025" # stored "2025"
      )
    end
  end

  context "with a Stripe payment method that is not a card" do
    let(:payment_method) { create(:payment_method, organization:, customer:, details: {type: "sepa_debit"}) }

    it "renders only its type" do
      expect(result["details"]).to eq("type" => "sepa_debit")
    end
  end

  context "with internal values only, as on a migrated payment method" do
    let(:payment_method) do
      create(:payment_method, organization:, customer:, details: {provider_customer_id: "CU123", from_migration: true})
    end

    it "renders empty details" do
      expect(result["details"]).to eq({})
    end
  end

  context "without details, as on rows created before they were stored" do
    let(:payment_method) { create(:payment_method, organization:, customer:, details: {}) }

    it "renders empty details" do
      expect(result["details"]).to eq({})
    end
  end

  context "when the payment method is deleted" do
    before { payment_method.discard! }

    it "renders the deletion time" do
      expect(result["deleted_at"]).to eq(payment_method.deleted_at.iso8601)
    end
  end
end
