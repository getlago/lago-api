# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::HandleIncomingWebhookService do
  subject(:result) do
    described_class.call(organization_id: organization.id, code:, body:, webhook_id:, timestamp:, signature:)
  end

  let_it_be(:organization) { create(:organization) }
  let(:whop_provider) { create(:whop_provider, organization:) }
  let(:code) { whop_provider.code }
  let(:body) { File.read("spec/fixtures/whop/payment_succeeded_event.json") }
  let(:webhook_id) { "msg_Lago1234567890" }
  let(:timestamp) { Time.current.to_i.to_s }
  let(:signature) { "v1,#{sign(whop_provider.webhook_secret)}" }

  def sign(secret)
    Base64.strict_encode64(OpenSSL::HMAC.digest("SHA256", secret, "#{webhook_id}.#{timestamp}.#{body}"))
  end

  it "enqueues the event for the provider that received it" do
    expect(result).to be_success
    expect(result.event).to eq(body)
    expect(PaymentProviders::Whop::HandleEventJob).to have_been_enqueued.with(payment_provider: whop_provider, event: body)
  end

  context "when the header lists several signatures" do
    let(:signature) { "v1,#{sign("ws_rotated")} v1,#{sign(whop_provider.webhook_secret)}" }

    it "accepts any valid one" do
      expect(result).to be_success
    end
  end

  context "when the signature does not match" do
    let(:signature) { "v1,#{sign("ws_other")}" }

    it "refuses the webhook" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("webhook_error")
      expect(PaymentProviders::Whop::HandleEventJob).not_to have_been_enqueued
    end
  end

  context "when the timestamp is too old" do
    let(:timestamp) { 10.minutes.ago.to_i.to_s }

    it "refuses the webhook" do
      expect(result.error.code).to eq("webhook_error")
    end
  end

  context "when the webhook secret is not registered yet" do
    let(:whop_provider) { create(:whop_provider, organization:, webhook_secret: nil) }
    let(:signature) { "v1,anything" }

    it "refuses the webhook" do
      expect(result.error.code).to eq("webhook_error")
    end
  end

  context "when the provider does not exist" do
    let(:code) { "unknown" }

    it "returns the lookup failure" do
      expect(result.error.code).to eq("payment_provider_not_found")
    end
  end
end
