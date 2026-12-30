# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::BaseService do
  subject(:webhook_service) { WebhooksSpec::DummyClass.new(object:, options:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:object) { invoice }
  let(:options) { {} }
  let(:previous_webhook) { nil }

  describe ".call" do
    it "creates a pending webhook" do
      webhook_service.call

      webhook = Webhook.order(created_at: :desc).first

      expect(webhook.status).to eq("pending")
      expect(webhook.retries).to be_zero
      expect(webhook.webhook_type).to eq("dummy.test")
      expect(webhook.endpoint).to eq(webhook.webhook_endpoint.webhook_url)
      expect(webhook.object_id).to eq(invoice.id)
      expect(webhook.object_type).to eq("Invoice")
      expect(webhook.http_status).to be_nil
      expect(webhook.response).to be_nil
      expect(webhook.payload.keys).to eq %w[webhook_type object_type organization_id dummy]
    end

    it "stores the payload on object storage instead of the database" do
      webhook_service.call

      webhook = Webhook.order(created_at: :desc).first

      expect(webhook.payload_key).to start_with("webhooks/")
      expect(webhook.read_attribute(:payload)).to be_nil
    end

    context "when the organization is deactivated" do
      include_context "with self-serve enabled"

      let(:object) { create(:invoice, organization: create(:organization, :deactivated)) }

      it "stores a webhook queued before the deactivation as failed, without sending it" do
        perform_enqueued_jobs(only: SendHttpWebhookJob) { webhook_service.call }

        webhook = object.organization.webhooks.sole
        expect(webhook).to be_failed
        expect(webhook.webhook_type).to eq("dummy.test")
        expect(webhook.response).to eq("Organization is deactivated")
        expect(WebMock).not_to have_requested(:post, webhook.endpoint)
      end
    end

    context "when the object changes before delivery" do
      before do
        allow(V1::InvoiceSerializer).to receive(:new).and_call_original
        invoice.update!(number: "mutated-before-delivery")
      end

      it "uses the owning handler serializer and the object's current state" do
        webhook_service.call

        expect(V1::InvoiceSerializer).to have_received(:new).with(invoice, root_name: "invoice")
        expect(Webhook.order(created_at: :desc).first.payload["dummy"]).to include(
          "number" => "mutated-before-delivery"
        )
      end
    end

    context "when options are nil" do
      let(:options) { nil }

      it "serializes the object as before" do
        webhook_service.call

        expect(Webhook.order(created_at: :desc).first.payload.fetch("dummy")).to include("number" => invoice.number)
      end
    end

    context "with a serializer that declares an expansion for webhooks" do
      subject(:webhook_service) { WebhooksSpec::ExpandingClass.new(object:, options:) }

      it "embeds the expansion in the body" do
        webhook_service.call

        expect(Webhook.order(created_at: :desc).first.payload.fetch("dummy")).to eq(
          "lago_id" => invoice.id,
          "customer" => {"external_id" => customer.external_id}
        )
      end

      context "when the service builds it with webhook: false" do
        subject(:webhook_service) { WebhooksSpec::FlatClass.new(object:, options:) }

        it "keeps the body flat" do
          webhook_service.call

          expect(Webhook.order(created_at: :desc).first.payload.fetch("dummy")).to eq("lago_id" => invoice.id)
        end
      end
    end

    context "when organization has one webhook endpoint" do
      it "enqueues one http job" do
        webhook_service.call

        expect(SendHttpWebhookJob).to have_been_enqueued.once
      end
    end

    context "when SIDEKIQ_WEBHOOK is true" do
      before { ENV["SIDEKIQ_WEBHOOK"] = "true" }
      after { ENV.delete("SIDEKIQ_WEBHOOK") }

      it "enqueues the http job on the webhook_worker queue" do
        webhook_service.call

        expect(SendHttpWebhookJob).to have_been_enqueued.on_queue("webhook_worker")
      end
    end

    context "when organization has 2 webhook endpoints" do
      it "calls 2 webhooks" do
        create(:webhook_endpoint, organization:)
        object.reload
        webhook_service.call

        expect(SendHttpWebhookJob).to have_been_enqueued.twice
      end
    end

    context "without webhook endpoint" do
      let(:customer) { create(:customer, organization:) }
      let(:organization) { create(:organization) }

      before do
        organization.webhook_endpoints.destroy_all
      end

      it "does not create the webhook model" do
        webhook_service.call

        expect(SendHttpWebhookJob).not_to have_been_enqueued
        expect(Webhook.where(object: invoice)).not_to exist
      end
    end

    context "with deleted webhook endpoint" do
      before do
        endpoint = create(:webhook_endpoint, organization:)

        # Preload the webhook end-points
        invoice.organization.webhook_endpoints

        # Manually delete the first endpoint to simulate the race condition
        Organization.connection.execute("DELETE FROM webhook_endpoints WHERE id = '#{endpoint.id}'")
      end

      it "creates only one webhook" do
        expect { webhook_service.call }.to change(Webhook, :count).by(1)

        expect(SendHttpWebhookJob).to have_been_enqueued.once
      end
    end

    context "with event filtering enabled" do
      context "when event type does not match" do
        before do
          webhook_endpoint = organization.webhook_endpoints.first
          webhook_endpoint.event_types = ["other.type"]
          webhook_endpoint.save(validate: false) # disable validation because "other.type" isn't a correct event type
          object.reload
        end

        it "does not create the webhook model" do
          webhook_service.call

          expect(SendHttpWebhookJob).not_to have_been_enqueued
          expect(Webhook.where(object: invoice)).not_to exist
        end
      end

      context "when event type matches" do
        before do
          webhook_endpoint = organization.webhook_endpoints.first
          webhook_endpoint.event_types = ["dummy.test"]
          webhook_endpoint.save(validate: false) # disable validation because "dummy.test" isn't a correct event type
          object.reload
        end

        it "creates the webhook model" do
          webhook_service.call

          expect(SendHttpWebhookJob).to have_been_enqueued.once
          expect(Webhook.where(object: invoice)).to exist
        end
      end

      context "when event_types doesn't contain any types" do
        before do
          webhook_endpoint = organization.webhook_endpoints.first
          webhook_endpoint.event_types = []
          webhook_endpoint.save!
          object.reload
        end

        it "does not create the webhook model" do
          webhook_service.call

          expect(SendHttpWebhookJob).not_to have_been_enqueued
          expect(Webhook.where(object: invoice)).not_to exist
        end
      end

      context "when event type is null" do
        before do
          webhook_endpoint = organization.webhook_endpoints.first
          webhook_endpoint.event_types = nil
          webhook_endpoint.save!
          object.reload
        end

        it "creates the webhook model" do
          webhook_service.call

          expect(SendHttpWebhookJob).to have_been_enqueued.once
          expect(Webhook.where(object: invoice)).to exist
        end
      end
    end

    context "when the event is product-catalog-only" do
      subject(:webhook_service) { WebhooksSpec::CatalogClass.new(object:, options:) }

      context "when product catalog is disabled and endpoint subscribes to all events" do
        before do
          allow(object.organization).to receive(:product_catalog_enabled?).and_return(false)
        end

        it "does not create a webhook or enqueue delivery" do
          webhook_service.call

          expect(Webhook.where(object: invoice)).not_to exist
          expect(SendHttpWebhookJob).not_to have_been_enqueued
        end
      end

      context "when product catalog is enabled" do
        before do
          allow(object.organization).to receive(:product_catalog_enabled?).and_return(true)
        end

        it "creates the catalog webhook" do
          webhook_service.call

          expect(Webhook.where(object: invoice)).to exist
          expect(SendHttpWebhookJob).to have_been_enqueued.once
        end
      end
    end

    context "when a legacy event is sent while product catalog is disabled" do
      before do
        allow(object.organization).to receive(:product_catalog_enabled?).and_return(false)
      end

      it "still creates the legacy webhook" do
        webhook_service.call

        expect(Webhook.where(object: invoice)).to exist
        expect(SendHttpWebhookJob).to have_been_enqueued.once
      end
    end
  end
end

module WebhooksSpec
  class DummyClass < Webhooks::BaseService
    def current_organization
      @current_organization ||= object.organization
    end

    def object_serializer
      ::V1::InvoiceSerializer.new(
        object,
        root_name: "invoice"
      )
    end

    def webhook_type
      "dummy.test"
    end

    def object_type
      "dummy"
    end
  end

  class CatalogClass < DummyClass
    def webhook_type
      "product.created"
    end

    def object_type
      "product"
    end
  end

  class CustomerIdSerializer < ModelSerializer
    def serialize = {external_id: model.external_id}
  end

  # Declares an expansion for webhooks, as the v2 serializers of contracts and rate cards do.
  class ExpandingSerializer < ModelSerializer
    expandable :customer, serializer: CustomerIdSerializer, webhooks: true

    def serialize = {lago_id: model.id}
  end

  # Builds it without a webhook option, as most webhook services do.
  class ExpandingClass < DummyClass
    def object_serializer
      ExpandingSerializer.new(object, root_name: "invoice")
    end
  end

  # Builds it with webhook: false, as rate_card.deleted does.
  class FlatClass < DummyClass
    def object_serializer
      ExpandingSerializer.new(object, root_name: "invoice", webhook: false)
    end
  end
end
