# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::FetchQuickbooksPreferencesService do
  subject(:result) { described_class.call(integration:) }

  let(:organization) { create(:organization) }
  let(:integration) { create(:quickbooks_integration, organization:, settings:) }
  let(:realm_id) { "1234567890" }
  let(:settings) { {realm_id:, sandbox: false, sync_invoices: true, sync_credit_notes: true, sync_payments: true} }
  let(:proxy_url) { "https://api.nango.dev/proxy/v3/company/1234567890/preferences" }
  let(:response_status) { 200 }
  let(:response_body) do
    File.read(Rails.root.join("spec/fixtures/integration_aggregator/quickbooks_preferences_response.json"))
  end
  let(:limiter) { instance_double(Throttling::Base, check: true) }

  before do
    allow(Throttling).to receive(:for).and_call_original
    allow(Throttling).to receive(:for).with(:quickbooks).and_return(limiter)

    stub_request(:get, proxy_url)
      .with(headers: {"Provider-Config-Key" => "quickbooks", "Connection-Id" => integration.connection_id})
      .to_return(status: response_status, body: response_body, headers: {"Content-Type" => "application/json"})
  end

  def expect_lookup_failure
    expect(result).not_to be_success
    expect(result.error.code).to eq("preferences_lookup_failed")
    expect(result.error.message).not_to include("1234567890")
  end

  context "when automatically apply credits is on" do
    it "returns true, throttled as a QuickBooks call" do
      expect(result).to be_success
      expect(result.auto_apply_credit).to be(true)
      expect(limiter).to have_received(:check)
    end
  end

  context "when automatically apply credits is off" do
    let(:response_body) { {"Preferences" => {"SalesFormsPrefs" => {"AutoApplyCredit" => false}}}.to_json }

    it "returns false" do
      expect(result.auto_apply_credit).to be(false)
    end
  end

  context "when the setting is missing" do
    let(:response_body) { {"Preferences" => {"SalesFormsPrefs" => {}}}.to_json }

    it { expect_lookup_failure }
  end

  context "when QuickBooks answers a client error" do
    let(:response_status) { 400 }
    let(:response_body) { {error: {message: "boom"}}.to_json }

    it { expect_lookup_failure }
  end

  context "when Nango answers 503" do
    let(:response_status) { 503 }
    let(:response_body) { {error: {message: "Service Unavailable"}}.to_json }

    it "raises a retryable error without the realm id" do
      expect { result }.to raise_error(LagoHttpClient::HttpError) { |error| expect(error.message).not_to include(realm_id) }
    end
  end

  context "when the request times out" do
    before { stub_request(:get, proxy_url).to_timeout }

    it { expect_lookup_failure }
  end

  context "when the body is not JSON" do
    let(:response_body) { "not json" }

    it { expect_lookup_failure }
  end

  context "when the body is a JSON array" do
    let(:response_body) { [].to_json }

    it { expect_lookup_failure }
  end

  context "when QuickBooks answers 429" do
    let(:response_status) { 429 }
    let(:response_body) { {error: {message: "Too Many Requests"}}.to_json }

    it "waits for the next window" do
      expect { result }.to raise_error(BaseService::NextWindowThrottlingError)
    end
  end

  context "without a realm id" do
    let(:realm_id) { nil }

    it "fails without calling QuickBooks" do
      expect_lookup_failure
      expect(WebMock).not_to have_requested(:get, /preferences/)
    end
  end
end
