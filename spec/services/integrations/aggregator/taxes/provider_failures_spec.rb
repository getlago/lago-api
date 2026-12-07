# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Taxes::ProviderFailures do
  describe ".errors" do
    it "lists the throttling error and the retryable provider errors" do
      expect(described_class.errors).to eq(
        [BaseService::ThrottlingError, *Integrations::Aggregator::BaseService.retryable_errors]
      )
    end
  end

  describe ".fail!" do
    subject(:failure) { described_class.fail!(result: BaseService::Result.new, error:, provider: "anrok") }

    let(:endpoint) { "https://api.nango.dev/action/trigger" }

    context "with a throttling error" do
      let(:error) { BaseService::ThrottlingError.new(provider_name: "avalara") }

      it "returns a too many provider requests failure naming the error's provider" do
        expect(failure).to be_failure
        expect(failure.error).to be_a(BaseService::TooManyProviderRequestsFailure)
        expect(failure.error).to have_attributes(provider_name: "avalara", error:)
      end
    end

    context "with a request limit error" do
      let(:error) { Integrations::Aggregator::RequestLimitError.new(LagoHttpClient::HttpError.new(429, "limit", endpoint)) }

      it "returns a too many provider requests failure naming the provider" do
        expect(failure.error).to be_a(BaseService::TooManyProviderRequestsFailure)
        expect(failure.error).to have_attributes(provider_name: "anrok", error:)
      end
    end

    context "with a request limit answered as a third party failure" do
      subject(:failure) do
        described_class.fail!(result: BaseService::Result.new, error:, provider: "anrok", request_limit: :third_party)
      end

      let(:error) { BaseService::ThrottlingError.new(provider_name: "anrok") }

      it "returns a third party failure with a fixed message" do
        expect(failure.error).to be_a(BaseService::ThirdPartyFailure)
        expect(failure.error).to have_attributes(
          third_party: "anrok",
          error_code: nil,
          error_message: "The tax provider is temporarily unavailable. Try again later."
        )
      end
    end

    context "with another retryable error" do
      let(:error) { Integrations::Aggregator::BadGatewayError.new("Bad Gateway", endpoint) }

      before { allow(Rails.logger).to receive(:warn) }

      it "returns a third party failure with a fixed message and logs the raw error" do
        expect(failure.error).to be_a(BaseService::ThirdPartyFailure)
        expect(failure.error).to have_attributes(
          third_party: "anrok",
          error_code: nil,
          error_message: "The tax provider is temporarily unavailable. Try again later."
        )
        expect(Rails.logger).to have_received(:warn)
          .with("Tax provider anrok failed: Integrations::Aggregator::BadGatewayError: #{error.message}")
      end
    end
  end
end
