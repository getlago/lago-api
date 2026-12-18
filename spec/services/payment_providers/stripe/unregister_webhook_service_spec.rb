# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::UnregisterWebhookService do
  subject(:result) { described_class.call(payment_provider) }

  let(:payment_provider) { create(:stripe_provider, webhook_id: "we_123") }
  let(:webhook_endpoint_url) { "https://api.stripe.com/v1/webhook_endpoints/we_123" }
  let(:response) { {status: 200, body: {id: "we_123", object: "webhook_endpoint", deleted: true}.to_json} }

  before { stub_request(:delete, webhook_endpoint_url).to_return(response) }

  it "deletes the endpoint with the connection's key and forgets it" do
    expect(result).to be_success
    expect(payment_provider.reload.webhook_id).to be_nil
    expect(a_request(:delete, webhook_endpoint_url).with(headers: {"Authorization" => "Bearer #{payment_provider.secret_key}"}))
      .to have_been_made.once
  end

  context "with a deleted connection" do
    before { payment_provider.discard! }

    it "deletes its endpoint too" do
      expect(result).to be_success
      expect(PaymentProviders::BaseProvider.with_discarded.find(payment_provider.id).webhook_id).to be_nil
    end

    context "when a live connection reuses its code" do
      before { create(:stripe_provider, organization: payment_provider.organization, code: payment_provider.code) }

      it "forgets its endpoint all the same" do
        expect(result).to be_success
        expect(PaymentProviders::BaseProvider.with_discarded.find(payment_provider.id).webhook_id).to be_nil
      end
    end
  end

  context "without an endpoint" do
    let(:payment_provider) { create(:stripe_provider) }

    it "does not call Stripe" do
      expect(result).to be_success
      expect(a_request(:delete, /api\.stripe\.com/)).not_to have_been_made
    end
  end

  context "when the endpoint is already gone" do
    let(:response) { {status: 404, body: {error: {message: "No such webhook endpoint", code: "resource_missing"}}.to_json} }

    it "forgets it" do
      expect(result).to be_success
      expect(payment_provider.reload.webhook_id).to be_nil
    end
  end

  context "when Stripe refuses the key" do
    let(:response) { {status: 401, body: {error: {message: "Invalid API Key provided"}}.to_json} }

    it "leaves it, as nothing can delete it" do
      expect(result).to be_success
      expect(payment_provider.reload.webhook_id).to eq("we_123")
    end
  end

  context "when Stripe is unavailable" do
    let(:response) { {status: 500, body: {error: {message: "Internal error"}}.to_json} }

    it "raises with the endpoint still to delete" do
      expect { result }.to raise_error(Stripe::APIError)
      expect(payment_provider.reload.webhook_id).to eq("we_123")
    end
  end
end
