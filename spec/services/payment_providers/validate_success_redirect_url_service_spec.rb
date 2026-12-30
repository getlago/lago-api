# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::ValidateSuccessRedirectUrlService do
  describe ".call" do
    subject(:result) { described_class.call(success_redirect_url:, provider_customer:) }

    let(:success_redirect_url) { "https://app.eu.getlago.com/activate-production" }
    let(:provider_customer) { build_stubbed(:stripe_customer) }
    let(:allowed_origins) { ["https://app.getlago.com", "https://app.eu.getlago.com"] }

    before { allow(Rails.application.config).to receive(:success_redirect_allowed_origins).and_return(allowed_origins) }

    it { is_expected.to be_success }

    context "with exactly 1,024 characters" do
      let(:success_redirect_url) { "https://app.eu.getlago.com/".ljust(1024, "a") }

      it { is_expected.to be_success }
    end

    context "without a URL" do
      let(:success_redirect_url) { nil }
      let(:provider_customer) { build_stubbed(:adyen_customer) }

      it { is_expected.to be_success }
    end

    context "with a malformed URL" do
      let(:success_redirect_url) { "app.eu.getlago.com" }

      it "returns a validation failure" do
        expect(result.error.messages).to eq(success_redirect_url: ["url_is_invalid"])
      end
    end

    context "with a URL over the limit" do
      let(:success_redirect_url) { "https://app.eu.getlago.com/".ljust(1025, "a") }

      it "returns a validation failure with the limit" do
        expect(result.error.messages).to eq(success_redirect_url: ["value_is_too_long"])
        expect(result.error.meta).to eq(success_redirect_url: {max_length: 1024})
      end
    end

    context "with no allowed origin" do
      let(:allowed_origins) { [] }

      it "returns a validation failure" do
        expect(result.error.messages).to eq(success_redirect_url: ["url_not_allowed"])
      end
    end

    context "with a customer of another provider" do
      let(:provider_customer) { build_stubbed(:whop_customer) }

      it "returns a validation failure" do
        expect(result.error.messages).to eq(success_redirect_url: ["not_supported_by_payment_provider"])
      end
    end
  end
end
