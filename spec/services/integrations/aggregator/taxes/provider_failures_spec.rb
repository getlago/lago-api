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

  describe ".customer_address_refused?" do
    [
      "customerAddressCouldNotResolve",
      "customerAddressCouldNotResolve: Customer address could not resolve",
      "validation: customer.zip_code: Missing parameter",
      "validation: customer_zip_code: Missing parameter",
      "validation: 001: Error: customer_zip_code: Missing parameter | Label: lookup if customer zip is an army base | " \
        "Code: [usDigitalServiceLogic-usDigitalServiceLogic:26]",
      "validation: 002: Error: Invalid zip code! Please send either a Zip9, or a Zip5 | " \
        "Label: lookup if customer zip is an army base | Code: [usDigitalServiceLogic-usDigitalServiceLogic:26]",
      "validation: 003: Error: invalid zip code | Label: internal lookup returned unexpected result | " \
        "Code: [usDigitalServiceLogic-usDigitalServiceLogic:147]",
      "validation: 999: Error: ServiceTypeForCategoryLookup: No tax rates spec found for kp - federal | " \
        "Label: lookup service type | Code: [vatGstLogic-vatGstLogic:240]",
      "validation: customer.country: Invalid value",
      "validation: customer.tax_region: Invalid value",
      "validation: transaction.date: Invalid value; customer.country: Invalid value"
    ].each do |message|
      it "is true for #{message.inspect}" do
        expect(described_class.customer_address_refused?(message)).to be(true)
      end
    end

    [
      nil,
      "tax_category_code_missing: A fee has no Fonoa tax category code",
      "too_many_lines: Fonoa accepts at most 100 lines per calculation",
      "amount_mismatch: Fonoa net total does not match the lines sent",
      "validation: supplier.country: Invalid value",
      "validation: supplier.zip_code: Missing parameter",
      "validation: 001: Error: supplier_zip_code: Missing parameter",
      "validation: 999: Error: supplier zip maps to no region | Label: internal lookup returned unexpected result | " \
        "Code: [usOriginLogic-usOriginLogic:119]",
      "validation: 999: Error: No tax rates spec found for kp | Label: lookup: use and enjoyment - positive | " \
        "Code: [generalServicesLogic-generalServicesLogic:66]",
      "validation: 999: Error: The given key 'fs_9999999999' was not present in the dictionary. | " \
        "Label: lookup service type | Code: [vatGstLogic-vatGstLogic:240]",
      "validation: transaction.currency: Invalid value",
      "validation: customer.taxable: Invalid value",
      "validation: customer.country_code: Invalid value",
      "validation: transaction.date: Must match the date of customer.country: FR"
    ].each do |message|
      it "is false for #{message.inspect}" do
        expect(described_class.customer_address_refused?(message)).to be(false)
      end
    end
  end

  describe ".fail!" do
    subject(:failure) { described_class.fail!(result: BaseService::Result.new, error:, provider: "anrok") }

    let(:endpoint) { "https://api.nango.dev/action/trigger" }

    context "with a throttling error" do
      let(:error) { BaseService::ThrottlingError.new(provider_name: "avalara") }

      before { allow(Sentry).to receive(:capture_message) }

      it "returns a too many provider requests failure naming the error's provider, without a report" do
        expect(failure).to be_failure
        expect(failure.error).to be_a(BaseService::TooManyProviderRequestsFailure)
        expect(failure.error).to have_attributes(provider_name: "avalara", error:)
        expect(Sentry).not_to have_received(:capture_message)
      end
    end

    context "with a request limit error" do
      let(:error) { Integrations::Aggregator::RequestLimitError.new(LagoHttpClient::HttpError.new(429, "limit", endpoint)) }

      before { allow(Sentry).to receive(:capture_message) }

      it "returns a too many provider requests failure with a fixed message and reports the raw error" do
        expect(failure.error).to be_a(BaseService::TooManyProviderRequestsFailure)
        expect(failure.error.provider_name).to eq("anrok")
        expect(failure.error.error).to be_a(BaseService::ThrottlingError)
        expect(failure.error.error.message).to eq("Service anrok is not available. Try again later.")
        expect(Sentry).to have_received(:capture_message).with(
          "Tax provider anrok failed on a request",
          level: :warning,
          extra: {provider: "anrok", error_class: "Integrations::Aggregator::RequestLimitError", error_message: error.message}
        )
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

      before { allow(Sentry).to receive(:capture_message) }

      it "returns a third party failure with a fixed message and reports the raw error" do
        expect(failure.error).to be_a(BaseService::ThirdPartyFailure)
        expect(failure.error).to have_attributes(
          third_party: "anrok",
          error_code: nil,
          error_message: "The tax provider is temporarily unavailable. Try again later."
        )
        expect(Sentry).to have_received(:capture_message).with(
          "Tax provider anrok failed on a request",
          level: :warning,
          extra: {provider: "anrok", error_class: "Integrations::Aggregator::BadGatewayError", error_message: error.message}
        )
      end
    end
  end
end
