# frozen_string_literal: true

require "rails_helper"

RSpec.describe V2::PaymentMethodSerializer do
  subject(:result) { JSON.parse(described_class.new(payment_method, root_name: "payment_method").to_json)["payment_method"] }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:payment_method) { create(:payment_method, organization:, customer:, provider_method_id: "pm_123", details:) }
  let(:details) { {brand: "Visa", last4: "9876"} }

  let(:expected_payload) do
    {
      "lago_id" => payment_method.id,
      "lago_customer_id" => customer.id,
      "external_customer_id" => customer.external_id,
      "is_default" => true,
      "payment_provider_code" => payment_method.payment_provider.code,
      "payment_provider_name" => payment_method.payment_provider.name,
      "payment_provider_type" => "stripe",
      "provider_method_id" => "pm_123",
      "details" => expected_details,
      "created_at" => payment_method.created_at.iso8601,
      "updated_at" => payment_method.updated_at.iso8601,
      "deleted_at" => nil
    }
  end
  let(:expected_details) { {"brand" => "Visa", "last4" => "9876"} }

  it "serializes the payment method" do
    expect(result).to eq(expected_payload)
  end

  context "with card details stored by Stripe" do
    let(:details) { {type: "card", brand: "american_express", last4: "0005", expiration_month: 2, expiration_year: 2027} }
    let(:expected_details) do
      {
        "type" => "card",
        "brand" => "american_express",
        "last4" => "0005",
        "expiration_month" => "02", # stored 2
        "expiration_year" => "2027" # stored 2027
      }
    end

    it "zero-pads the integer month and renders the year as a string" do
      expect(result).to eq(expected_payload)
    end
  end

  context "with card details stored by Moneyhash" do
    # Moneyhash sends a null card type, which is compacted away before saving
    let(:details) do
      {
        brand: "Visa",
        last4: "0000",
        expiration_month: "02",
        expiration_year: "26",
        card_holder_name: "Card Holder",
        issuer: "Bank"
      }
    end
    let(:expected_details) do
      {
        "brand" => "Visa",
        "last4" => "0000",
        "expiration_month" => "02",
        "expiration_year" => "2026" # stored "26"
      }
    end

    it "expands the year and leaves the holder name and issuer out" do
      expect(result).to eq(expected_payload)
    end
  end

  context "with an unpadded string month and a four-digit string year" do
    let(:details) { {expiration_month: "5", expiration_year: "2025"} }
    let(:expected_details) do
      {
        "expiration_month" => "05", # stored "5"
        "expiration_year" => "2025" # stored "2025"
      }
    end

    it "zero-pads the month and keeps the year" do
      expect(result).to eq(expected_payload)
    end
  end

  context "with a Stripe payment method that is not a card" do
    let(:details) { {type: "sepa_debit"} }
    let(:expected_details) { {"type" => "sepa_debit"} }

    it "renders only its type" do
      expect(result).to eq(expected_payload)
    end
  end

  context "with blank and non-scalar values under allowed keys" do
    let(:details) { {type: "", brand: nil, last4: {value: "4242"}, expiration_month: [2], expiration_year: 2030} }
    let(:expected_details) { {"expiration_year" => "2030"} }

    it "leaves them out" do
      expect(result).to eq(expected_payload)
    end
  end

  context "with internal values only, as on a migrated payment method" do
    let(:details) { {provider_customer_id: "CU123", from_migration: true} }
    let(:expected_details) { {} }

    it "renders empty details" do
      expect(result).to eq(expected_payload)
    end
  end

  context "without details, as on rows created before they were stored" do
    let(:details) { {} }
    let(:expected_details) { {} }

    it "renders empty details" do
      expect(result).to eq(expected_payload)
    end
  end

  context "when the payment method is deleted" do
    before { payment_method.discard! }

    it "renders the deletion time" do
      expect(result).to eq(expected_payload.merge("deleted_at" => payment_method.deleted_at.iso8601))
    end
  end
end
