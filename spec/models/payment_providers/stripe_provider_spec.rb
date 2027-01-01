# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::StripeProvider do
  subject(:stripe_provider) { build(:stripe_provider, attributes) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }
  let(:attributes) {}

  it { is_expected.to validate_length_of(:success_redirect_url).is_at_most(1024).allow_nil }
  it { is_expected.to validate_presence_of(:name) }

  describe "stripe error classification" do
    it "splits stripe errors into transient and permanent, with no overlap" do
      transient = described_class::TRANSIENT_ERRORS
      permanent = described_class::PERMANENT_ERRORS

      expect(transient).to match_array([::Stripe::APIConnectionError, ::Stripe::APIError, ::Stripe::RateLimitError])
      expect(permanent).to match_array([::Stripe::AuthenticationError, ::Stripe::InvalidRequestError, ::Stripe::PermissionError])
      expect(transient & permanent).to be_empty
      expect(transient + permanent).to all(be < ::Stripe::StripeError)
    end
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:secret_key) }
    it { is_expected.to allow_value(nil).for(:success_redirect_url) }
    it { is_expected.to allow_value("https://example.com/success").for(:success_redirect_url) }
    it { is_expected.not_to allow_value("invalid-url").for(:success_redirect_url) }

    it "validates uniqueness of the code" do
      expect(stripe_provider).to validate_uniqueness_of(:code).scoped_to(:organization_id)
    end
  end

  describe "secret_key" do
    it "assigns and retrieve a secret key" do
      stripe_provider.secret_key = "foo_bar"
      expect(stripe_provider.secret_key).to eq("foo_bar")
    end
  end

  describe "webhook_id" do
    it "assigns and retrieve a setting" do
      stripe_provider.webhook_id = "webhook_id"
      expect(stripe_provider.webhook_id).to eq("webhook_id")
    end
  end

  describe "webhook_secret" do
    it "assigns and retrieve a setting" do
      stripe_provider.webhook_secret = "secret"
      expect(stripe_provider.webhook_secret).to eq("secret")
    end
  end

  describe "#success_redirect_url" do
    let(:success_redirect_url) { Faker::Internet.url }

    before { stripe_provider.success_redirect_url = success_redirect_url }

    it "returns the url" do
      expect(stripe_provider.success_redirect_url).to eq success_redirect_url
    end
  end

  describe "#seller_profile" do
    it "assigns and retrieve a setting" do
      stripe_provider.seller_profile = "profile_test_123"
      expect(stripe_provider.seller_profile).to eq("profile_test_123")
    end
  end

  describe "#retriable_authentication_failure?" do
    subject(:method_call) { stripe_provider.retriable_authentication_failure?(error_code, payment:) }

    let(:error_code) { described_class::NEED_3DS_ERROR_CODE }
    let(:payment) { create(:payment, payable: create(:invoice)) }

    context "when the error is not an authentication failure" do
      let(:error_code) { "card_declined" }

      before { stripe_provider.supports_3ds = true }

      it "returns false" do
        expect(method_call).to eq(false)
      end
    end

    context "when the connection supports 3DS" do
      before { stripe_provider.supports_3ds = true }

      it "returns true" do
        expect(method_call).to eq(true)
      end
    end

    context "when the connection does not support 3DS" do
      it "returns false" do
        expect(method_call).to eq(false)
      end

      context "when the payment activates a payment-gated subscription" do
        before { allow(payment).to receive(:gated_subscription_activation?).and_return(true) }

        it "returns true" do
          expect(method_call).to eq(true)
        end
      end
    end
  end

  describe ".to_stripe_amount" do
    subject(:stripe_amount) { described_class.to_stripe_amount(amount_cents, currency) }

    let(:amount_cents) { 50_000 }

    %w[HUF ISK UGX].each do |override_currency|
      context "when the currency is #{override_currency}" do
        let(:currency) { override_currency }

        it "converts the amount to hundredths" do
          expect(stripe_amount).to eq(50_000 * 100) # Stripe reads #{override_currency} in hundredths
        end
      end
    end

    %w[EUR USD JPY].each do |other_currency|
      context "when the currency is #{other_currency}" do
        let(:currency) { other_currency }

        it "returns the amount unchanged" do
          expect(stripe_amount).to eq(50_000)
        end
      end
    end

    context "when the currency is lowercase" do
      let(:currency) { "huf" }

      it "converts the amount to hundredths" do
        expect(stripe_amount).to eq(50_000 * 100) # Stripe reads HUF in hundredths
      end
    end

    context "when the currency is a Symbol" do
      let(:currency) { :huf }

      it "converts the amount to hundredths" do
        expect(stripe_amount).to eq(50_000 * 100) # Stripe reads HUF in hundredths
      end
    end
  end

  describe ".from_stripe_amount" do
    subject(:lago_amount) { described_class.from_stripe_amount(amount, currency) }

    let(:amount) { 5_000_000 }

    %w[HUF ISK UGX].each do |override_currency|
      context "when the currency is #{override_currency}" do
        let(:currency) { override_currency }

        it "converts the amount back from hundredths" do
          expect(lago_amount).to eq(5_000_000 / 100) # Stripe sends #{override_currency} in hundredths
        end
      end
    end

    %w[EUR USD JPY].each do |other_currency|
      context "when the currency is #{other_currency}" do
        let(:currency) { other_currency }

        it "returns the amount unchanged" do
          expect(lago_amount).to eq(5_000_000)
        end
      end
    end

    context "when the currency is lowercase" do
      let(:currency) { "huf" }

      it "converts the amount back from hundredths" do
        expect(lago_amount).to eq(5_000_000 / 100) # Stripe sends HUF in hundredths
      end
    end

    context "when the currency is a Symbol" do
      let(:currency) { :huf }

      it "converts the amount back from hundredths" do
        expect(lago_amount).to eq(5_000_000 / 100) # Stripe sends HUF in hundredths
      end
    end

    context "when the amount is nil" do
      let(:amount) { nil }
      let(:currency) { "huf" }

      it "returns nil" do
        expect(lago_amount).to be_nil
      end
    end
  end

  describe "require_terms_of_service_consent" do
    it "assigns and retrieve a setting" do
      stripe_provider.require_terms_of_service_consent = true
      expect(stripe_provider.require_terms_of_service_consent).to eq(true)
    end

    it "defaults to false when not set" do
      expect(stripe_provider.require_terms_of_service_consent).to be(false)
    end
  end

  describe "invoice_in_stripe" do
    it "defaults to false when not set" do
      expect(stripe_provider.invoice_in_stripe).to be(false)
    end
  end

  describe "#webhook_events" do
    it "returns the payment events only" do
      expect(stripe_provider.webhook_events).to eq(described_class::WEBHOOKS_EVENTS)
    end

    context "when the connection invoices in Stripe" do
      let(:attributes) { {invoice_in_stripe: true} }

      it "adds the invoice events" do
        expect(stripe_provider.webhook_events)
          .to eq(described_class::WEBHOOKS_EVENTS + %w[invoice.paid invoice.payment_failed])
      end
    end
  end

  describe "#invoicing_integration" do
    subject(:stripe_provider) { create(:stripe_provider) }

    let(:other_connection) { create(:stripe_provider) }
    let(:other_integration) { create(:stripe_invoicing_integration, stripe_provider: other_connection) }
    let(:other_organization_integration) do
      create(:stripe_invoicing_integration, organization: create(:organization), stripe_provider:)
    end

    before do
      other_integration
      other_organization_integration
    end

    it "returns nil when this connection has no row in its organization" do
      expect(stripe_provider.invoicing_integration).to be_nil
    end

    context "when the connection has a row" do
      let(:integration) { create(:stripe_invoicing_integration, stripe_provider:) }

      before { integration }

      it "returns its own row next to the row of a second connection" do
        expect(stripe_provider.invoicing_integration).to eq(integration)
        expect(other_connection.invoicing_integration).to eq(other_integration)
      end
    end
  end

  describe "#test_mode_credentials?" do
    it "is false for a live secret or restricted key" do
      expect(build(:stripe_provider, secret_key: "sk_live_123")).not_to be_test_mode_credentials
      expect(build(:stripe_provider, secret_key: "rk_live_123")).not_to be_test_mode_credentials
    end

    it "is true for a test secret or restricted key" do
      expect(build(:stripe_provider, secret_key: "sk_test_123")).to be_test_mode_credentials
      expect(build(:stripe_provider, secret_key: "rk_test_123")).to be_test_mode_credentials
    end

    it "is false for a key that does not prove test mode" do
      expect(build(:stripe_provider, secret_key: "whsec_123")).not_to be_test_mode_credentials
      expect(build(:stripe_provider, secret_key: nil)).not_to be_test_mode_credentials
    end
  end
end
