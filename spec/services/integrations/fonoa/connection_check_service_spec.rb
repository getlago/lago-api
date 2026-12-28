# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::ConnectionCheckService do
  subject(:result) { described_class.call(integration:) }

  let(:integration) { build(:fonoa_integration, organization:, secrets: {api_key: "fonoa-key"}.to_json) }
  let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
  let(:status) { 200 }
  let(:body) { {data: {id: "calc_1", result: {total_net: 0, total_indirect_tax_amount: 0, items: []}}}.to_json }

  let_it_be(:organization) { create(:organization) }

  before do
    stub_const("LagoHttpClient::Client::RETRY_BACKOFF_RANGE", 0.0..0.0)
    stub_request(:post, calculations_url).to_return(status:, body:, headers: {"Content-Type" => "application/json"})
  end

  it "sends one zero-amount draft calculation with the API key" do
    travel_to(Time.zone.parse("2026-12-21T10:30:00Z")) { result }

    expect(result).to be_success
    expect(WebMock).to have_requested(:post, calculations_url).with(
      headers: {"Ocp-Apim-Subscription-Key" => "fonoa-key"},
      body: {
        supplier: {taxable: true, country: "fr"},
        customer: {taxable: false, country: "fr"},
        transaction: {
          currency: "EUR",
          price_includes_tax: false,
          date: "2026-12-21T10:30:00+00:00",
          description: "lago_connection_check",
          items: [{id: "1", unit_price: 0.0, quantity: 1, tax_category_code: "fs_0504020000"}]
        }
      }.to_json
    ).once
  end

  context "with the production environment" do
    let(:integration) { build(:fonoa_integration, organization:, settings: {environment: "production", lookup_enabled: false}) }
    let(:calculations_url) { "https://api.fonoa.com/tax/v2/calculations" }

    it "calls the production host" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:post, calculations_url).once
    end
  end

  [401, 403].each do |refused_status|
    context "when Fonoa answers #{refused_status}" do
      let(:status) { refused_status }
      let(:body) { "" }

      it "answers invalid_api_key on the API key" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq({api_key: ["invalid_api_key"]})
      end
    end
  end

  context "when Fonoa accepts the key but refuses the sample line" do
    let(:status) { 400 }
    let(:body) { {errors: [{field: "customer.country", message: "Invalid value"}]}.to_json }

    it "passes the check" do
      expect(result).to be_success
    end
  end

  context "when Fonoa answers an unexpected status" do
    let(:status) { 404 }
    let(:body) { "" }

    it "returns the unexpected error of the client" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.error_code).to eq("unexpected_error")
      expect(result.error.error_message).to eq("Fonoa answered HTTP 404")
    end
  end

  context "when Fonoa answers a body that is not a JSON object" do
    let(:body) { "not json" }

    it "returns the unexpected error of the client" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.error_code).to eq("unexpected_error")
    end
  end

  context "when Fonoa is unavailable" do
    let(:status) { 503 }
    let(:body) { "" }

    it "returns a third party failure without raising" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.error_code).to eq("service_unavailable")
      expect(result.error.error_message).to eq("Fonoa answered HTTP 503 on POST /tax/v2/calculations")
    end
  end

  context "when Fonoa throttles the request" do
    let(:status) { 429 }
    let(:body) { "" }

    it "raises a throttling error" do
      expect { result }.to raise_error(BaseService::ThrottlingError)
    end
  end
end
