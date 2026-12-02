# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::HandleIncomingWebhookService do
  subject(:result) { described_class.call(inbound_webhook:) }

  let(:inbound_webhook) { create :inbound_webhook }
  let(:webhook_payload) { JSON.parse(inbound_webhook.payload) }
  let(:event_result) { Stripe::Event.construct_from(webhook_payload) }

  it "checks the webhook" do
    expect(result).to be_success
    expect(result.event).to eq(event_result)
    expect(PaymentProviders::Stripe::HandleEventJob).to have_been_enqueued
  end

  context "when failing to parse payload" do
    let(:inbound_webhook) { create :inbound_webhook, payload: "invalid" }

    it "returns an error" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ServiceFailure)
      expect(result.error.code).to eq("webhook_error")
      expect(result.error.error_message).to eq("Invalid payload")
    end
  end

  context "with a live event" do
    let(:inbound_webhook) do
      create(:inbound_webhook, organization:, code: "stripe_1", payload:, signature: signature_header("whsec_live", signed_at))
    end
    let(:payload) { {id: "evt_123", livemode: true}.to_json }
    let(:organization) { create(:organization) }
    let(:signed_at) { Time.current }

    def signature_header(secret, timestamp)
      Stripe::Webhook::Signature.generate_header(timestamp, Stripe::Webhook::Signature.compute_signature(timestamp, payload, secret))
    end

    it "handles it in production" do
      expect(result).to be_success
      expect(PaymentProviders::Stripe::HandleEventJob).to have_been_enqueued
    end

    context "when the organization is a sandbox" do
      include_context "with mocked security logger"

      let(:organization) { create(:organization, :sandbox) }
      let(:payment_provider) { create(:stripe_provider, organization:, code: "stripe_1", webhook_secret: "whsec_live") }
      let(:other_provider) { create(:stripe_provider, organization:, code: "stripe_2") }

      before do
        payment_provider
        other_provider
      end

      it "deletes the connection it came through instead of handling it" do
        expect(result).to be_success
        expect(organization.payment_providers).to eq([other_provider])
        expect(SendWebhookJob).to have_been_enqueued.with("payment_provider.error", payment_provider, hash_including(:provider_error))
        expect(PaymentProviders::Stripe::HandleEventJob).not_to have_been_enqueued
      end

      context "when the event was signed long before it is handled" do
        let(:signed_at) { 1.hour.ago }

        it "still deletes the connection" do
          expect(result).to be_success
          expect(organization.payment_providers).to eq([other_provider])
        end
      end

      context "when the connection has no webhook secret, as its endpoint registration failed" do
        let(:payment_provider) { create(:stripe_provider, organization:, code: "stripe_1", webhook_secret: nil) }

        it "keeps it" do
          expect(result).to be_success
          expect(organization.payment_providers).to match_array([payment_provider, other_provider])
          expect(PaymentProviders::Stripe::HandleEventJob).not_to have_been_enqueued
        end
      end

      context "with a test-mode event" do
        let(:payload) { {id: "evt_123", livemode: false}.to_json }

        it "handles it and keeps the connection" do
          expect(result).to be_success
          expect(PaymentProviders::Stripe::HandleEventJob).to have_been_enqueued
          expect(organization.payment_providers).to match_array([payment_provider, other_provider])
          expect(SendWebhookJob).not_to have_been_enqueued
        end
      end

      context "when the connection is already deleted" do
        let(:payment_provider) { create(:stripe_provider, organization:, code: "stripe_1", deleted_at: Time.current) }

        it "ignores the event" do
          expect(result).to be_success
          expect(organization.payment_providers).to eq([other_provider])
          expect(PaymentProviders::Stripe::HandleEventJob).not_to have_been_enqueued
        end
      end

      context "when the connection was deleted but its endpoint delete failed" do
        let(:payment_provider) do
          create(:stripe_provider, organization:, code: "stripe_1", webhook_secret: "whsec_live", webhook_id: "we_left", deleted_at: 1.minute.ago)
        end

        before do
          stub_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/we_left")
            .to_return(status: 200, body: {id: "we_left", object: "webhook_endpoint", deleted: true}.to_json)
        end

        it "deletes the endpoint that sent the event" do
          expect(result).to be_success
          expect(a_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/we_left")).to have_been_made.once
          expect(payment_provider.reload.webhook_id).to be_nil
          expect(PaymentProviders::Stripe::HandleEventJob).not_to have_been_enqueued
        end
      end

      context "when a newer connection took the code" do
        let(:payment_provider) { create(:stripe_provider, organization:, code: "stripe_1", webhook_secret: "whsec_test") }

        it "keeps it, as its endpoint did not send the event" do
          expect(result).to be_success
          expect(organization.payment_providers).to match_array([payment_provider, other_provider])
          expect(PaymentProviders::Stripe::HandleEventJob).not_to have_been_enqueued
        end
      end

      context "when the connection cannot be found" do
        before do
          allow(PaymentProviders::FindService).to receive(:call).and_return(
            BaseResult.new.service_failure!(code: "payment_provider_code_missing", message: "Payment provider code is missing")
          )
        end

        it "fails with the error" do
          expect(result.error.code).to eq("payment_provider_code_missing")
          expect(organization.payment_providers).to match_array([payment_provider, other_provider])
        end
      end
    end
  end
end
