# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::RotateKeyWebhookService do
  subject(:service) { described_class.new(payment_provider) }

  let_it_be(:organization) { create(:organization) }
  let(:payment_provider) { create(:stripe_provider, organization:, webhook_id: "we_123456", secret_key: "sk_test_new") }
  let(:retrieve_url) { "https://api.stripe.com/v1/webhook_endpoints/we_123456" }

  before do
    allow(PaymentProviders::Stripe::RefreshWebhookService).to receive(:call!)
    allow(PaymentProviders::Stripe::RegisterWebhookService).to receive(:call!)
    allow(PaymentProviders::Stripe::DisconnectLiveModeService).to receive(:call!)
  end

  def stub_retrieve(livemode: false)
    stub_request(:get, retrieve_url)
      .with(headers: {"Authorization" => "Bearer sk_test_new"})
      .and_return(status: 200, body: get_stripe_fixtures("webhook_endpoint_update_response.json") { |h| h["livemode"] = livemode })
  end

  def stub_retrieve_error(status:, type:, code:)
    stub_request(:get, retrieve_url)
      .and_return(status:, body: {error: {type:, code:, message: "Stripe error"}}.to_json)
  end

  context "when the new key belongs to the account of the stored endpoint" do
    before { stub_retrieve }

    it "keeps the stored endpoint and refreshes it" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::RefreshWebhookService).to have_received(:call!).with(payment_provider)
      expect(PaymentProviders::Stripe::RegisterWebhookService).not_to have_received(:call!)
      expect(payment_provider.reload.webhook_id).to eq("we_123456")
    end
  end

  context "when the new key cannot see the stored endpoint" do
    before { stub_retrieve_error(status: 404, type: "invalid_request_error", code: "resource_missing") }

    it "registers a new endpoint" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::RegisterWebhookService).to have_received(:call!).with(payment_provider)
      expect(PaymentProviders::Stripe::RefreshWebhookService).not_to have_received(:call!)
    end
  end

  context "when the new key is refused by Stripe" do
    before { stub_retrieve_error(status: 401, type: "invalid_request_error", code: nil) }

    it "lets the register service report it" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::RegisterWebhookService).to have_received(:call!).with(payment_provider)
    end
  end

  context "when the new key may not read webhook endpoints" do
    before { stub_retrieve_error(status: 403, type: "invalid_request_error", code: nil) }

    it "keeps the stored endpoint and delivers an error webhook" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::RegisterWebhookService).not_to have_received(:call!)
      expect(PaymentProviders::Stripe::RefreshWebhookService).not_to have_received(:call!)
      expect(payment_provider.reload.webhook_id).to eq("we_123456")
      expect(SendWebhookJob).to have_been_enqueued.with(
        "payment_provider.error",
        payment_provider,
        provider_error: {source: "stripe", action: "payment_provider.register_webhook", message: "Stripe error", code: nil}
      )
    end
  end

  context "when Stripe refuses the lookup for another reason" do
    before { stub_retrieve_error(status: 400, type: "invalid_request_error", code: "parameter_invalid_empty") }

    it "raises so the job reports it" do
      expect { service.call }.to raise_error(::Stripe::InvalidRequestError)

      expect(PaymentProviders::Stripe::RegisterWebhookService).not_to have_received(:call!)
    end
  end

  context "when no endpoint is stored" do
    let(:payment_provider) { create(:stripe_provider, organization:, webhook_id: nil, secret_key: "sk_test_new") }

    it "registers a new endpoint without a lookup" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::RegisterWebhookService).to have_received(:call!).with(payment_provider)
      expect(a_request(:get, /webhook_endpoints/)).not_to have_been_made
    end
  end

  context "when the provider was deleted" do
    before { payment_provider.discard! }

    it "does nothing" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::RegisterWebhookService).not_to have_received(:call!)
      expect(PaymentProviders::Stripe::RefreshWebhookService).not_to have_received(:call!)
    end
  end

  context "when a production organization keeps a live endpoint" do
    before { stub_retrieve(livemode: true) }

    it "refreshes it and keeps the connection" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::RefreshWebhookService).to have_received(:call!).with(payment_provider)
      expect(PaymentProviders::Stripe::DisconnectLiveModeService).not_to have_received(:call!)
    end
  end

  context "when a sandbox organization keeps its endpoint and Stripe reports it live" do
    let_it_be(:sandbox) { create(:organization, :sandbox) }
    let(:payment_provider) { create(:stripe_provider, organization: sandbox, webhook_id: "we_123456", secret_key: "sk_test_new") }

    before { stub_retrieve(livemode: true) }

    it "disconnects the live mode" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::DisconnectLiveModeService).to have_received(:call!).with(payment_provider)
    end
  end

  context "when disconnecting a sandbox from live mode is refused" do
    let_it_be(:sandbox) { create(:organization, :sandbox) }
    let(:payment_provider) { create(:stripe_provider, organization: sandbox, webhook_id: "we_123456", secret_key: "sk_test_new") }

    before do
      stub_retrieve(livemode: true)
      allow(PaymentProviders::Stripe::DisconnectLiveModeService).to receive(:call!).and_raise(::Stripe::PermissionError.new("Not allowed"))
    end

    it "fails instead of reporting it as an unreadable endpoint" do
      expect { service.call }.to raise_error(::Stripe::PermissionError)
    end
  end

  context "when a sandbox organization keeps its endpoint in test mode" do
    let_it_be(:sandbox) { create(:organization, :sandbox) }
    let(:payment_provider) { create(:stripe_provider, organization: sandbox, webhook_id: "we_123456", secret_key: "sk_test_new") }

    before { stub_retrieve(livemode: false) }

    it "keeps the connection" do
      expect(service.call).to be_success

      expect(PaymentProviders::Stripe::DisconnectLiveModeService).not_to have_received(:call!)
    end
  end
end
