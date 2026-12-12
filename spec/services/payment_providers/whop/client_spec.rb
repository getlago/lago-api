# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Client do
  subject(:client) { described_class.new(whop_provider) }

  let(:whop_provider) { create(:whop_provider) }

  describe ".amount_cents" do
    it "reads a money object" do
      expect(described_class.amount_cents({"amount" => "12.34", "currency" => "usd"}, "usd")).to eq(1234)
    end

    it "reads a bare number in the given currency" do
      expect(described_class.amount_cents(12.34, "usd")).to eq(1234)
    end

    it "follows the decimals of the currency" do
      expect(described_class.amount_cents({"amount" => "1500", "currency" => "jpy"}, "jpy")).to eq(1500)
      expect(described_class.amount_cents({"amount" => "1.234", "currency" => "kwd"}, "kwd")).to eq(1234)
    end

    it "returns nil without an amount or a currency" do
      expect(described_class.amount_cents(nil, "usd")).to be_nil
      expect(described_class.amount_cents("1.00", nil)).to be_nil
    end
  end

  describe "#latest_payment_method" do
    before do
      stub_request(:get, "https://api.whop.com/api/v1/payment_methods")
        .with(query: {member_id: "mber_1", first: "1", direction: "desc", expired: "false", broken: "false"})
        .to_return(status: 200, body: File.read("spec/fixtures/whop/payment_methods.json"))
    end

    it "asks for the most recent method that can still be charged" do
      expect(client.latest_payment_method(member_id: "mber_1")).to include("id" => "payt_Lago1234567890")
    end
  end

  describe "#create_payment" do
    before do
      stub_request(:post, "https://api.whop.com/api/v1/payments").to_return(status: 201, body: {id: "pay_1"}.to_json)
    end

    it "pins the API version and sends the idempotency key" do
      client.create_payment({account_id: "biz_1"}, idempotency_key: "payment-1")

      expect(WebMock).to have_requested(:post, "https://api.whop.com/api/v1/payments").with(
        headers: {
          "Authorization" => "Bearer #{whop_provider.api_key}",
          "Api-Version-Date" => PaymentProviders::WhopProvider::API_VERSION_DATE,
          "Idempotency-Key" => "payment-1"
        }
      )
    end
  end
end
