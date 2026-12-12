# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::RegisterWebhookService do
  subject(:result) { described_class.call(whop_provider, registration_id: "reg-1") }

  let(:whop_provider) { create(:whop_provider, webhook_id: nil, webhook_secret: nil) }
  let(:webhook_response) { File.read("spec/fixtures/whop/webhook.json") }
  let(:webhooks_url) { "https://api.whop.com/api/v1/webhooks" }

  before do
    stub_request(:post, webhooks_url).to_return(status: 200, body: webhook_response)
    stub_request(:delete, %r{\A#{webhooks_url}/}).to_return(status: 200, body: "{}")
  end

  it "registers the webhook on the Whop account and stores its secret" do
    expect(result).to be_success
    expect(whop_provider.reload).to have_attributes(
      webhook_id: "hook_Lago1234567890",
      webhook_secret: "ws_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    )

    expect(WebMock).to have_requested(:post, webhooks_url).with(
      headers: {
        "Authorization" => "Bearer #{whop_provider.api_key}",
        "Api-Version-Date" => PaymentProviders::WhopProvider::API_VERSION_DATE,
        "Idempotency-Key" => "lago-webhook-reg-1"
      },
      body: hash_including(
        "url" => whop_provider.webhook_url,
        "events" => PaymentProviders::WhopProvider::WEBHOOK_EVENTS,
        "resource_id" => whop_provider.account_id,
        "api_version_date" => PaymentProviders::WhopProvider::API_VERSION_DATE
      )
    )
    expect(WebMock).not_to have_requested(:delete, %r{\A#{webhooks_url}/})
  end

  context "when a webhook was already registered" do
    let(:whop_provider) { create(:whop_provider, webhook_id: "hook_Old1234567890") }

    it "replaces it and deletes the old one" do
      expect(result).to be_success
      expect(whop_provider.reload.webhook_id).to eq("hook_Lago1234567890")
      expect(WebMock).to have_requested(:delete, "#{webhooks_url}/hook_Old1234567890")
    end

    context "when the old one cannot be deleted" do
      before { stub_request(:delete, "#{webhooks_url}/hook_Old1234567890").to_return(status: 500, body: "{}") }

      it "keeps the new one" do
        expect(result).to be_success
        expect(whop_provider.reload.webhook_id).to eq("hook_Lago1234567890")
      end
    end
  end

  context "when a retry gets back the endpoint already stored" do
    let(:whop_provider) { create(:whop_provider, webhook_id: "hook_Lago1234567890") }

    it "deletes nothing" do
      expect(result).to be_success
      expect(WebMock).not_to have_requested(:delete, %r{\A#{webhooks_url}/})
    end
  end

  context "when the code changed during the registration" do
    before do
      allow(whop_provider).to receive(:with_lock).and_wrap_original do |original, &block|
        PaymentProviders::BaseProvider.where(id: whop_provider.id).update_all(code: "renamed") # rubocop:disable Rails/SkipsModelValidations
        original.call(&block)
      end
    end

    it "deletes the endpoint registered for the old code and keeps the stored one" do
      expect(result).to be_success
      expect(whop_provider.reload.webhook_id).to be_nil
      expect(WebMock).to have_requested(:delete, "#{webhooks_url}/hook_Lago1234567890")
    end
  end

  context "with a sandbox provider" do
    let(:whop_provider) { create(:whop_provider, sandbox: true, webhook_id: nil) }

    before do
      stub_request(:post, "https://sandbox-api.whop.com/api/v1/webhooks").to_return(status: 200, body: webhook_response)
    end

    it "registers on the sandbox API" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:post, "https://sandbox-api.whop.com/api/v1/webhooks")
    end
  end

  context "when Whop refuses the key" do
    before do
      stub_request(:post, webhooks_url)
        .to_return(status: 401, body: {error: {type: "unauthorized", message: "Invalid API key"}}.to_json)
    end

    it "sends an error webhook" do
      expect(result).to be_success
      expect(SendWebhookJob).to have_been_enqueued.with(
        "payment_provider.error",
        whop_provider,
        provider_error: hash_including(source: "whop", action: "payment_provider.register_webhook", code: "401")
      )
    end
  end

  context "when Whop is unavailable" do
    before { stub_request(:post, webhooks_url).to_return(status: 503, body: "{}") }

    it "raises so the job retries" do
      expect { result }.to raise_error(LagoHttpClient::HttpError)
    end
  end

  context "when the provider was deleted" do
    before { whop_provider.discard! }

    it "registers nothing" do
      expect(result).to be_success
      expect(WebMock).not_to have_requested(:post, webhooks_url)
    end
  end
end
