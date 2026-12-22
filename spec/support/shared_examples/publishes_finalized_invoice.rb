# frozen_string_literal: true

# The host group defines `publish_call` (a lambda that runs the service and returns its result; the name differs
# from the `service_call` value that other shared examples use),
# `organization` and `customer` (the customer of the invoice).
RSpec.shared_examples "publishes a finalized invoice" do |webhook:, after_commit: false, payment: true|
  def enqueue_matcher(job, after_commit)
    after_commit ? have_enqueued_job_after_commit(job) : have_enqueued_job(job)
  end

  context "when the invoice is published", :premium do
    before { allow(Invoices::Payments::CreateService).to receive(:call_async) }

    it "enqueues the #{webhook} webhook with the invoice" do
      expect { publish_call.call }.to enqueue_matcher(SendWebhookJob, after_commit).with(webhook, Invoice)
    end

    it "produces the #{webhook} activity log" do
      result = publish_call.call
      matcher = have_produced(webhook).with(result.invoice)

      expect(Utils::ActivityLog).to after_commit ? matcher.after_commit : matcher
    end

    it "enqueues the documents job" do
      expect { publish_call.call }.to enqueue_matcher(Invoices::GenerateDocumentsJob, after_commit)
    end

    if payment
      it "requests a payment" do
        publish_call.call

        expect(Invoices::Payments::CreateService).to have_received(:call_async).once
      end
    end

    context "without integration" do
      it "does not enqueue the accounting and HubSpot sync jobs" do
        publish_call.call

        expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
        expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).not_to have_been_enqueued
      end
    end

    context "with an accounting integration that syncs invoices" do
      before do
        integration = create(:netsuite_integration, organization:, sync_invoices: true)
        create(:netsuite_customer, integration:, customer:)
      end

      it "enqueues the accounting sync job" do
        expect { publish_call.call }.to enqueue_matcher(Integrations::Aggregator::Invoices::CreateJob, after_commit)
      end
    end

    context "with a HubSpot integration that syncs invoices" do
      before do
        integration = create(:hubspot_integration, organization:, sync_invoices: true)
        create(:hubspot_customer, integration:, customer:)
      end

      it "enqueues the HubSpot sync job" do
        expect { publish_call.call }
          .to enqueue_matcher(Integrations::Aggregator::Invoices::Hubspot::CreateJob, after_commit)
      end
    end
  end
end
