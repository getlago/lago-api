# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::DisconnectLiveModeService do
  subject(:result) { described_class.call(payment_provider) }

  include_context "with mocked security logger"

  let(:organization) { create(:organization, :sandbox) }
  let(:payment_provider) { create(:stripe_provider, organization:, webhook_id: "we_123") }
  let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: payment_provider.code) }
  let(:webhook_endpoint_url) { "https://api.stripe.com/v1/webhook_endpoints/we_123" }

  before do
    create(:stripe_customer, customer:, payment_provider:)
    stub_request(:delete, webhook_endpoint_url)
      .to_return(status: 200, body: {id: "we_123", object: "webhook_endpoint", deleted: true}.to_json)
  end

  it "deletes the connection and its Stripe webhook endpoint" do
    expect(result).to be_success
    expect(PaymentProviders::BaseProvider.with_discarded.find(payment_provider.id))
      .to have_attributes(discarded?: true, webhook_id: nil)
    expect(customer.reload).to have_attributes(payment_provider: nil, payment_provider_code: nil)
    expect(a_request(:delete, webhook_endpoint_url)).to have_been_made.once
  end

  it "tells the organization with a payment provider error webhook" do
    result

    expect(SendWebhookJob).to have_been_enqueued.with(
      "payment_provider.error",
      payment_provider,
      provider_error: {
        source: "stripe",
        action: "payment_provider.disconnect_live_mode",
        message: "This connection is in live mode, so it was turned off in the sandbox.",
        code: "sandbox_live_mode"
      }
    )
  end

  context "with an open Stripe checkout link" do
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_123") }
    let(:session_url) { "https://api.stripe.com/v1/checkout/sessions/cs_123" }

    before do
      payment_intent
      stub_request(:get, session_url)
        .to_return(status: 200, body: {id: "cs_123", object: "checkout.session", status: "open"}.to_json)
      stub_request(:post, "#{session_url}/expire")
        .to_return(status: 200, body: {id: "cs_123", object: "checkout.session", status: "expired"}.to_json)
    end

    it "expires it at Stripe, so no real card can pay it" do
      expect(result).to be_success
      expect(payment_intent.reload).to be_expired
      expect(a_request(:post, "#{session_url}/expire")).to have_been_made.once
    end

    context "when Stripe refuses the key" do
      before do
        stub_request(:get, session_url)
          .to_return(status: 401, body: {error: {message: "Invalid API Key provided"}}.to_json)
      end

      it "stops handing out the link and still deletes the connection" do
        expect(result).to be_success
        expect(payment_intent.reload).to be_expired
        expect(organization.payment_providers).to be_empty
      end
    end

    context "when Stripe fails for a while" do
      before do
        stub_request(:get, session_url)
          .to_return(status: 500, body: {error: {message: "Internal error"}}.to_json)
      end

      it "raises with the link open and the connection kept, so a retry expires it first" do
        expect { result }.to raise_error(Stripe::APIError)
        expect(payment_intent.reload).to be_active
        expect(organization.payment_providers).to eq([payment_provider])
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end
  end

  context "when an agent storefront uses the connection" do
    before { create(:agent_storefront_integration, organization:, stripe_provider: payment_provider) }

    it "deletes the connection all the same" do
      expect(result).to be_success
      expect(organization.payment_providers).to be_empty
      expect(a_request(:delete, webhook_endpoint_url)).to have_been_made.once
    end
  end

  context "when an earlier run disconnected it but failed to delete its endpoint" do
    before { payment_provider.discard! }

    it "deletes the endpoint without telling the organization again" do
      expect(result).to be_success
      expect(a_request(:delete, webhook_endpoint_url)).to have_been_made.once
      expect(PaymentProviders::BaseProvider.with_discarded.find(payment_provider.id).webhook_id).to be_nil
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when an earlier run disconnected it and deleted its endpoint" do
    before { payment_provider.update!(webhook_id: nil, deleted_at: Time.current) }

    it "does nothing more" do
      expect(result).to be_success
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(a_request(:delete, webhook_endpoint_url)).not_to have_been_made
    end
  end

  context "when Stripe refuses the key" do
    before do
      stub_request(:delete, webhook_endpoint_url)
        .to_return(status: 401, body: {error: {message: "Invalid API Key provided"}}.to_json)
    end

    it "still deletes the connection" do
      expect(result).to be_success
      expect(organization.payment_providers).to be_empty
    end
  end

  context "when the webhook endpoint is already gone" do
    before do
      stub_request(:delete, webhook_endpoint_url)
        .to_return(status: 404, body: {error: {message: "No such webhook endpoint", code: "resource_missing"}}.to_json)
    end

    it "still deletes the connection" do
      expect(result).to be_success
      expect(organization.payment_providers).to be_empty
    end
  end

  context "when Stripe is unavailable" do
    before do
      stub_request(:delete, webhook_endpoint_url)
        .to_return(status: 500, body: {error: {message: "Internal error"}}.to_json)
    end

    it "raises with the endpoint still to delete, once the connection is deleted" do
      expect { result }.to raise_error(Stripe::APIError)
      expect(organization.payment_providers).to be_empty
      expect(PaymentProviders::BaseProvider.with_discarded.find(payment_provider.id).webhook_id).to eq("we_123")
    end
  end

  context "without a Stripe webhook endpoint" do
    let(:payment_provider) { create(:stripe_provider, organization:) }

    it "deletes the connection without calling Stripe" do
      expect(result).to be_success
      expect(organization.payment_providers).to be_empty
      expect(a_request(:delete, webhook_endpoint_url)).not_to have_been_made
    end
  end

  context "with a production organization" do
    let(:organization) { create(:organization) }

    it "refuses it and keeps the connection" do
      expect(result.error.code).to eq("organization_not_sandbox")
      expect(organization.payment_providers).to eq([payment_provider])
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end
end
