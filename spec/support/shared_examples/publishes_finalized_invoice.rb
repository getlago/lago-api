# frozen_string_literal: true

# The host group defines `publish_call` (the call of the service, returning its result),
# `organization` and `customer` (the customer of the invoice).
# `log_after_commit` is false for a service that produces the log inside its own `after_commit` block.
# `order` adds an example on the order of the steps and on the transaction of the service: `:payment_last`,
# or `:no_payment` for a service that requests no payment.
RSpec.shared_examples "publishes a finalized invoice" do |webhook:, after_commit: false, payment: true, log_after_commit: after_commit, order: nil|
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
        expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).not_to have_been_enqueued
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
        expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).not_to have_been_enqueued
      end
    end

    context "with a HubSpot integration that syncs invoices" do
      before do
        integration = create(:hubspot_integration, organization:, sync_invoices: true)
        create(:hubspot_customer, integration:, customer:)
      end

      it "enqueues the HubSpot sync job" do
        result = nil

        expect { result = publish_call }
          .to enqueue_matcher(Integrations::Aggregator::Invoices::Hubspot::CreateJob, after_commit)
          .with(hash_including(invoice: Invoice))
        expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).to have_been_enqueued.with(hash_including(invoice: result.invoice))
        expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
      end
    end

    if order
      context "with both an accounting and a HubSpot integration" do
        let(:publish_steps) { [] }
        let(:logs_before_webhook) { [] }

        before do
          accounting_integration = create(:netsuite_integration, organization:, sync_invoices: true)
          create(:netsuite_customer, integration: accounting_integration, customer:)
          hubspot_integration = create(:hubspot_integration, organization:, sync_invoices: true)
          create(:hubspot_customer, integration: hubspot_integration, customer:)

          allow(Invoices::Payments::CreateService).to receive(:call_async) do
            publish_steps << [Invoices::Payments::CreateService, ApplicationRecord.connection.open_transactions]
          end
        end

        # Records each publish job when it is enqueued, with the number of transactions open at that time.
        def record_publish_jobs(webhook, &)
          publish_jobs = [
            SendWebhookJob,
            Invoices::GenerateDocumentsJob,
            Integrations::Aggregator::Invoices::CreateJob,
            Integrations::Aggregator::Invoices::Hubspot::CreateJob
          ]
          recorder = lambda do |*, payload|
            job = payload[:job]
            next if publish_jobs.exclude?(job.class)
            next if job.is_a?(SendWebhookJob) && job.arguments.first != webhook

            publish_steps << [job.class, ApplicationRecord.connection.open_transactions]
            logs_before_webhook.concat(ActivityLogRecorder.logs) if job.is_a?(SendWebhookJob)
          end

          ActiveSupport::Notifications.subscribed(recorder, "enqueue.active_job", &)
        end

        it "publishes outside the transaction of the service, in order" do
          open_transactions = ApplicationRecord.connection.open_transactions
          result = record_publish_jobs(webhook) { publish_call }
          steps = publish_steps.map(&:first)
          payment_steps = (order == :payment_last) ? [Invoices::Payments::CreateService] : []

          expect(steps).to contain_exactly(
            SendWebhookJob,
            Invoices::GenerateDocumentsJob,
            Integrations::Aggregator::Invoices::CreateJob,
            Integrations::Aggregator::Invoices::Hubspot::CreateJob,
            *payment_steps
          )
          expect(steps.first).to eq(SendWebhookJob)
          expect(steps.last).to eq(Invoices::Payments::CreateService) if order == :payment_last
          expect(publish_steps.map(&:last)).to all(eq(open_transactions))

          # The webhook is sent after the transaction, so a log sent inside it would come first.
          logged_invoices = logs_before_webhook.select { it.activity_type == webhook }.map(&:object)
          expect(logged_invoices).not_to include(result.invoice)
        end
      end
    end
  end
end
