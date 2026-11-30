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
    expect(PaymentProviders::BaseProvider.with_discarded.find(payment_provider.id)).to be_discarded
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

  context "when Stripe refuses to delete the webhook endpoint" do
    before do
      stub_request(:delete, webhook_endpoint_url)
        .to_return(status: 401, body: {error: {message: "Invalid API Key provided"}}.to_json)
    end

    it "still deletes the connection" do
      expect(result).to be_success
      expect(organization.payment_providers).to be_empty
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
