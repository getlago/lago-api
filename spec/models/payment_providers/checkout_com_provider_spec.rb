# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CheckoutComProvider do
  subject(:checkout_com_provider) { build(:checkout_com_provider) }

  describe "validations" do
    it { is_expected.to validate_presence_of(:secret_key) }
    it { is_expected.to validate_presence_of(:webhook_secret) }
    it { is_expected.to validate_presence_of(:api_prefix) }
    it { is_expected.to validate_presence_of(:name) }
    it { is_expected.to allow_value("abcd1234").for(:api_prefix) }
    it { is_expected.not_to allow_value("too-long-prefix").for(:api_prefix) }
    it { is_expected.to allow_value(nil).for(:processing_channel_id) }
    it { is_expected.to allow_value("pc_#{"a" * 26}").for(:processing_channel_id) }
    it { is_expected.not_to allow_value("channel_1").for(:processing_channel_id) }
    it { is_expected.to allow_value(nil).for(:success_redirect_url) }
    it { is_expected.not_to allow_value("invalid-url").for(:success_redirect_url) }

    it "validates uniqueness of the code" do
      expect(checkout_com_provider).to validate_uniqueness_of(:code).scoped_to(:organization_id)
    end
  end

  describe "#payment_type" do
    it "returns checkout_com" do
      expect(checkout_com_provider.payment_type).to eq("checkout_com")
    end
  end

  describe "#test_mode_credentials?" do
    it "is true for a sandbox secret key" do
      expect(build(:checkout_com_provider, secret_key: "sk_sbox_abc")).to be_test_mode_credentials
    end

    it "is false for a live secret key" do
      expect(build(:checkout_com_provider, secret_key: "sk_abc")).not_to be_test_mode_credentials
    end
  end

  describe "#base_url" do
    it "uses the sandbox host with the merchant prefix for a sandbox key" do
      provider = build(:checkout_com_provider, secret_key: "sk_sbox_abc", api_prefix: "abcd1234")

      expect(provider.base_url).to eq("https://abcd1234.api.sandbox.checkout.com")
    end

    it "uses the production host with the merchant prefix for a live key" do
      provider = build(:checkout_com_provider, secret_key: "sk_abc", api_prefix: "wxyz9876")

      expect(provider.base_url).to eq("https://wxyz9876.api.checkout.com")
    end
  end

  describe ".to_checkout_com_amount / .from_checkout_com_amount" do
    it "passes minor units through for a two-decimal currency" do
      expect(described_class.to_checkout_com_amount(1000, "USD")).to eq(1000)
      expect(described_class.from_checkout_com_amount(1000, "USD")).to eq(1000)
    end

    it "passes whole units through for a zero-decimal currency" do
      expect(described_class.to_checkout_com_amount(1000, "JPY")).to eq(1000)
      expect(described_class.from_checkout_com_amount(1000, "JPY")).to eq(1000)
    end

    it "converts CLP whole pesos to the hundredths Checkout.com expects" do
      expect(described_class.to_checkout_com_amount(1050, "CLP")).to eq(105_000)
      expect(described_class.from_checkout_com_amount(105_000, "CLP")).to eq(1050)
    end

    it "returns nil for a nil amount" do
      expect(described_class.to_checkout_com_amount(nil, "USD")).to be_nil
      expect(described_class.from_checkout_com_amount(nil, "USD")).to be_nil
    end
  end

  describe "#determine_payment_status" do
    it "maps Checkout.com statuses to Lago statuses" do
      expect(checkout_com_provider.determine_payment_status("Captured")).to eq(:succeeded)
      expect(checkout_com_provider.determine_payment_status("Authorized")).to eq(:processing)
      expect(checkout_com_provider.determine_payment_status("Pending")).to eq(:processing)
      expect(checkout_com_provider.determine_payment_status("Declined")).to eq(:failed)
      expect(checkout_com_provider.determine_payment_status("Voided")).to eq(:failed)
    end
  end
end
