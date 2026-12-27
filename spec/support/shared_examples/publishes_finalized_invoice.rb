# frozen_string_literal: true

# The host group defines `publish_call` (the call of the service, returning its result),
# `organization` and `customer` (the customer of the invoice).
# `log_after_commit` is false for a service that produces the log inside its own `after_commit` block.
RSpec.shared_examples "publishes a finalized invoice" do |webhook:, after_commit: false, payment: true, log_after_commit: after_commit|
  def enqueue_matcher(job, after_commit)
    after_commit ? have_enqueued_job_after_commit(job) : have_enqueued_job(job)
  end

  context "when the invoice is published" do
    before { allow(Invoices::Payments::CreateService).to receive(:call_async) }

    it "enqueues the #{webhook} webhook with the invoice" do
      result = nil

      expect { result = publish_call }.to enqueue_matcher(SendWebhookJob, after_commit).with(webhook, Invoice)
      expect(SendWebhookJob).to have_been_enqueued.with(webhook, result.invoice)
    end

    it "produces the #{webhook} activity log" do
      result = publish_call
      matcher = have_produced(webhook).with(result.invoice)

      expect(Utils::ActivityLog).to log_after_commit ? matcher.after_commit : matcher
    end

    it "enqueues the documents job" do
      result = nil

      expect { result = publish_call }
        .to enqueue_matcher(Invoices::GenerateDocumentsJob, after_commit).with(hash_including(invoice: Invoice))
      expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.with(hash_including(invoice: result.invoice))
    end

    if payment
      it "requests a payment" do
        result = publish_call

        expect(Invoices::Payments::CreateService)
          .to have_received(:call_async).with(hash_including(invoice: result.invoice)).once
      end
    end

    context "without integration" do
      it "does not enqueue the accounting and HubSpot sync jobs" do
        publish_call

        expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
        expect(Integrations::HandleEventJob).not_to have_been_enqueued
      end
    end

    context "with an accounting integration that syncs invoices" do
      before do
        integration = create(:netsuite_integration, organization:, sync_invoices: true)
        create(:netsuite_customer, integration:, customer:)
      end

      it "enqueues the accounting sync job" do
        result = nil

        expect { result = publish_call }
          .to enqueue_matcher(Integrations::Aggregator::Invoices::CreateJob, after_commit)
          .with(hash_including(invoice: Invoice))
        expect(Integrations::Aggregator::Invoices::CreateJob).to have_been_enqueued.with(hash_including(invoice: result.invoice))
        expect(Integrations::HandleEventJob).not_to have_been_enqueued
      end
    end

    context "with a Xero integration that syncs invoices" do
      let(:xero_customer) { create(:xero_customer, integration: create(:xero_integration, organization:, sync_invoices: true), customer:) }

      before { xero_customer }

      it "enqueues the Xero sync through the shared job" do
        result = nil

        expect { result = publish_call }
          .to enqueue_matcher(Integrations::HandleEventJob, after_commit).with("invoice_finalized", Invoice, xero_customer)
        expect(Integrations::HandleEventJob).to have_been_enqueued.with("invoice_finalized", result.invoice, xero_customer)
        expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
      end
    end

    context "with a HubSpot integration that syncs invoices" do
      let(:hubspot_customer) { create(:hubspot_customer, integration: create(:hubspot_integration, organization:, sync_invoices: true), customer:) }

      before { hubspot_customer }

      it "enqueues the HubSpot sync through the shared job" do
        result = nil

        expect { result = publish_call }
          .to enqueue_matcher(Integrations::HandleEventJob, after_commit).with("invoice_finalized", Invoice, hubspot_customer)
        expect(Integrations::HandleEventJob).to have_been_enqueued.with("invoice_finalized", result.invoice, hubspot_customer)
        expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
      end
    end
  end
end
