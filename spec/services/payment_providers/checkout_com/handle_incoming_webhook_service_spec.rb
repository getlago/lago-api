# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CheckoutCom::HandleIncomingWebhookService do
  subject(:webhook_service) { described_class.new(organization_id:, body:, signature:, code:) }

  let_it_be(:organization) { create(:organization) }

  let(:organization_id) { organization.id }
  let(:webhook_secret) { "webhook_signing_secret" }
  let(:checkout_com_provider) { create(:checkout_com_provider, organization:, webhook_secret:) }
  let(:code) { nil }
  let(:body) do
    {
      id: "evt_123",
      type: "payment_captured",
      data: {id: "pay_123", amount: 1000, currency: "USD", metadata: {lago_payable_type: "Invoice"}}
    }.to_json
  end
  let(:signature) { OpenSSL::HMAC.hexdigest("sha256", webhook_secret, body) }

  before { checkout_com_provider }

  describe "#call" do
    it "enqueues the event job when the signature is valid" do
      result = webhook_service.call

      expect(result).to be_success
      expect(PaymentProviders::CheckoutCom::HandleEventJob).to have_been_enqueued
    end

    context "when the signature is invalid" do
      let(:signature) { "invalid_signature" }

      it "returns a webhook error and does not enqueue the job" do
        result = webhook_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ServiceFailure)
        expect(result.error.code).to eq("webhook_error")
        expect(PaymentProviders::CheckoutCom::HandleEventJob).not_to have_been_enqueued
      end
    end

    context "when the body was tampered with after signing" do
      let(:signature) { OpenSSL::HMAC.hexdigest("sha256", webhook_secret, body.sub("1000", "1")) }

      it "returns a webhook error" do
        expect(webhook_service.call).not_to be_success
      end
    end
  end
end
