# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::RegisterWebhookService do
  subject(:provider_service) { described_class.new(payment_provider) }

  let_it_be(:organization) { create(:organization) }
  let(:payment_provider) { create(:stripe_provider, organization:, code: "stripe_sandbox") }

  describe ".call" do
    let(:url) { "#{ENV["LAGO_API_URL"]}/webhooks/stripe/#{organization.id}?code=stripe_sandbox" }
    let(:expected_request_body) do
      {
        enabled_events: PaymentProviders::StripeProvider::WEBHOOKS_EVENTS,
        url:,
        api_version: ::Stripe.api_version
      }
    end
    let(:stripe_api_response) do
      get_stripe_fixtures("webhook_endpoint_create_response.json") do |h|
        h["url"] = url
      end
    end

    before do
      stub_const("ENV", ENV.to_h.merge("LAGO_API_URL" => "https://billing.example.com"))
      stub_request(:post, "https://api.stripe.com/v1/webhook_endpoints")
        .with(body: expected_request_body)
        .and_return(status: 200, body: stripe_api_response)
    end

    it "registers a webhook on stripe" do
      result = provider_service.call

      expect(result).to be_success
      expect(payment_provider.reload.webhook_id).to eq(JSON.parse(stripe_api_response)["id"])
    end

    context "when a setting is saved while Stripe registers the endpoint" do
      before do
        allow(::Stripe::WebhookEndpoint).to receive(:create).and_wrap_original do |original, *args|
          PaymentProviders::StripeProvider.find(payment_provider.id).update!(success_redirect_url: "https://example.com/done")
          original.call(*args)
        end
      end

      it "keeps the setting" do
        expect(provider_service.call).to be_success

        payment_provider.reload
        expect(payment_provider.success_redirect_url).to eq("https://example.com/done")
        expect(payment_provider.webhook_id).to eq(JSON.parse(stripe_api_response)["id"])
      end
    end

    context "when another key is saved while Stripe registers the endpoint" do
      before do
        allow(::Stripe::WebhookEndpoint).to receive(:create).and_wrap_original do |original, *args|
          PaymentProviders::StripeProvider.find(payment_provider.id).update!(secret_key: "sk_test_newer", webhook_id: "we_newer")
          original.call(*args)
        end
        stub_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/#{created_id}")
          .and_return(status: delete_status, body: delete_body.to_json)
      end

      let(:created_id) { JSON.parse(stripe_api_response)["id"] }
      let!(:old_key) { payment_provider.secret_key }
      let(:delete_status) { 200 }
      let(:delete_body) { {id: created_id, deleted: true} }

      it "leaves the endpoint of the newer key" do
        expect(provider_service.call).to be_success

        expect(payment_provider.reload.webhook_id).to eq("we_newer")
      end

      it "deletes the endpoint it made, with the key that made it" do
        provider_service.call

        expect(a_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/#{created_id}")
          .with(headers: {"Authorization" => "Bearer #{old_key}"})).to have_been_made.once
      end

      context "when that endpoint is already gone" do
        let(:delete_status) { 404 }
        let(:delete_body) { {error: {type: "invalid_request_error", code: "resource_missing", message: "No such webhook endpoint"}} }

        it "succeeds" do
          expect(provider_service.call).to be_success
        end
      end
    end

    context "when authentication fails on stripe API" do
      before do
        allow(::Stripe::WebhookEndpoint)
          .to receive(:create)
          .and_raise(::Stripe::AuthenticationError.new(
            "This API call cannot be made with a publishable API key. Please use a secret API key. You can find a list of your API keys at https://dashboard.stripe.com/account/apikeys."
          ))
      end

      it "delivers an error webhook" do
        result = provider_service.call

        expect(result).to be_success

        expect(SendWebhookJob).to have_been_enqueued
          .with(
            "payment_provider.error",
            payment_provider,
            provider_error: {
              source: "stripe",
              action: "payment_provider.register_webhook",
              message: "This API call cannot be made with a publishable API key. Please use a secret API key. You can find a list of your API keys at https://dashboard.stripe.com/account/apikeys.",
              code: nil
            }
          )
      end
    end

    context "when the webhook limit is reached" do
      before do
        allow(::Stripe::WebhookEndpoint)
          .to receive(:create)
          .and_raise(::Stripe::InvalidRequestError.new(
            "You have reached the maximum of 16 test webhook endpoints.", {}
          ))
      end

      it "delivers an error webhook" do
        payment_provider.update!(secret_key: "sk_test_#{payment_provider.secret_key}")
        result = provider_service.call

        expect(result).to be_success

        expect(SendWebhookJob).to have_been_enqueued
          .with(
            "payment_provider.error",
            payment_provider,
            provider_error: {
              source: "stripe",
              action: "payment_provider.register_webhook",
              message: "You have reached the maximum of 16 test webhook endpoints.",
              code: nil
            }
          )
      end
    end

    context "when overriding version" do
      subject(:provider_service) { described_class.new(payment_provider, version: "YYYY-MM-DD.name") }

      let(:expected_request_body) do
        {
          enabled_events: PaymentProviders::StripeProvider::WEBHOOKS_EVENTS,
          url:,
          api_version: "YYYY-MM-DD.name"
        }
      end

      it "registers a webhook on stripe" do
        expect(provider_service.call).to be_success
      end
    end

    context "when the connection invoices in Stripe" do
      let(:payment_provider) { create(:stripe_provider, organization:, code: "stripe_sandbox", invoice_in_stripe: true) }

      # WebMock reads an indexed form array of more than ten items out of order, so the call is checked instead.
      before do
        allow(::Stripe::WebhookEndpoint).to receive(:create)
          .and_return(::Stripe::WebhookEndpoint.construct_from(JSON.parse(stripe_api_response)))
      end

      it "registers the endpoint with the invoice events" do
        expect(provider_service.call).to be_success

        expect(::Stripe::WebhookEndpoint).to have_received(:create).with(
          {
            url: URI(url),
            enabled_events: PaymentProviders::StripeProvider::WEBHOOKS_EVENTS + %w[invoice.paid invoice.payment_failed],
            api_version: ::Stripe.api_version
          },
          {api_key: payment_provider.secret_key}
        )
      end
    end

    context "when the organization is a sandbox and Stripe reports the key in test mode" do
      let_it_be(:sandbox) { create(:organization, :sandbox) }
      let(:payment_provider) { create(:stripe_provider, organization: sandbox, code: "stripe_sandbox") }
      let(:url) { "#{ENV["LAGO_API_URL"]}/webhooks/stripe/#{sandbox.id}?code=stripe_sandbox" }

      it "keeps the connection and stores its endpoint" do
        expect(provider_service.call).to be_success
        expect(sandbox.payment_providers).to eq([payment_provider])
        expect(payment_provider.reload.webhook_id).to eq(JSON.parse(stripe_api_response)["id"])
        expect(a_request(:delete, %r{\Ahttps://api.stripe.com/v1/webhook_endpoints/})).not_to have_been_made
      end
    end

    context "when Stripe reports the key live" do
      let(:stripe_api_response) do
        get_stripe_fixtures("webhook_endpoint_create_response.json") do |h|
          h["url"] = url
          h["livemode"] = true
        end
      end

      it "keeps the connection in production" do
        expect(provider_service.call).to be_success
        expect(organization.payment_providers).to eq([payment_provider])
      end

      context "when the organization is a sandbox" do
        include_context "with mocked security logger"

        let_it_be(:sandbox) { create(:organization, :sandbox) }
        let(:payment_provider) { create(:stripe_provider, organization: sandbox, code: "stripe_sandbox") }
        let(:url) { "#{ENV["LAGO_API_URL"]}/webhooks/stripe/#{sandbox.id}?code=stripe_sandbox" }
        let(:webhook_endpoint_url) { %r{\Ahttps://api.stripe.com/v1/webhook_endpoints/we_} }

        before { stub_request(:delete, webhook_endpoint_url).to_return(status: 200, body: "{}") }

        it "deletes the connection" do
          expect(provider_service.call).to be_success
          expect(sandbox.payment_providers).to be_empty
          expect(a_request(:delete, webhook_endpoint_url)).to have_been_made.once
        end
      end
    end

    context "when the connection was deleted before the job ran" do
      let(:payment_provider) { create(:stripe_provider, organization:, code: "stripe_sandbox", deleted_at: Time.current) }

      it "registers nothing" do
        expect(provider_service.call).to be_success
        expect(a_request(:post, "https://api.stripe.com/v1/webhook_endpoints")).not_to have_been_made
      end

      context "when a sandbox's live endpoint was left by a failed delete" do
        include_context "with mocked security logger"

        let_it_be(:sandbox) { create(:organization, :sandbox) }
        let(:payment_provider) do
          create(:stripe_provider, organization: sandbox, code: "stripe_sandbox", webhook_id: "we_left", deleted_at: Time.current)
        end

        before do
          stub_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/we_left")
            .to_return(status: 200, body: {id: "we_left", object: "webhook_endpoint", deleted: true}.to_json)
        end

        it "deletes it instead of registering another one" do
          expect(provider_service.call).to be_success
          expect(a_request(:post, "https://api.stripe.com/v1/webhook_endpoints")).not_to have_been_made
          expect(a_request(:delete, "https://api.stripe.com/v1/webhook_endpoints/we_left")).to have_been_made.once
          expect(payment_provider.reload.webhook_id).to be_nil
        end
      end
    end
  end
end
