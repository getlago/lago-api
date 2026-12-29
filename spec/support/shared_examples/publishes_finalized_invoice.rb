# frozen_string_literal: true

# The host group defines `publish_call` (the call of the service, returning its result),
# `organization` and `customer` (the customer of the invoice).
# `log_after_commit` is false for a service that produces the log inside its own `after_commit` block.
# `order` adds an example on the full order of the steps and on the transaction of the service: `:payment_last`,
# `:log_last` when the activity log comes after the payment, or `:no_payment` for a service that requests no payment.
# `payment: false` only leaves out the "requests a payment" example, so it can go with `order: :payment_last`.
# `before_commit`, used with `order`, adds an example that calls the service inside a transaction of the caller. It lists
# the steps that run before the commit of that transaction: `[]` for a service that defers every step. The other steps
# must run after the commit.
# Progressive billing leaves it out: `Idempotency.transaction` refuses to run inside another transaction.
RSpec.shared_examples "publishes a finalized invoice" do |webhook:, after_commit: false, payment: true, log_after_commit: after_commit, order: nil, before_commit: nil|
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
        let(:transactions_at_steps) { [] }

        before do
          accounting_integration = create(:netsuite_integration, organization:, sync_invoices: true)
          create(:netsuite_customer, integration: accounting_integration, customer:)
          hubspot_integration = create(:hubspot_integration, organization:, sync_invoices: true)
          create(:hubspot_customer, integration: hubspot_integration, customer:)

          allow(Invoices::Payments::CreateService).to receive(:call_async) do
            record_publish_step(webhook, Invoices::Payments::CreateService)
          end
        end

        # A log has no notification, so the logs sent since the previous step are added before the next one.
        def record_publish_logs(webhook)
          sent_logs = ActivityLogRecorder.logs.count { it.activity_type == webhook }
          (sent_logs - publish_steps.count(Utils::ActivityLog)).times { publish_steps << Utils::ActivityLog }
        end

        # Records a job or the payment request, with the number of transactions open at that time.
        def record_publish_step(webhook, step)
          record_publish_logs(webhook)
          publish_steps << step
          transactions_at_steps << ApplicationRecord.connection.open_transactions
        end

        def record_publish_steps(webhook, &)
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

            record_publish_step(webhook, job.class)
          end

          # The setup of a host can publish another invoice.
          ActivityLogRecorder.reset
          result = ActiveSupport::Notifications.subscribed(recorder, "enqueue.active_job", &)
          record_publish_logs(webhook)
          result
        end

        def expected_publish_steps(order)
          jobs = [
            Invoices::GenerateDocumentsJob,
            Integrations::Aggregator::Invoices::CreateJob,
            Integrations::Aggregator::Invoices::Hubspot::CreateJob
          ]

          {
            payment_last: [SendWebhookJob, Utils::ActivityLog, *jobs, Invoices::Payments::CreateService],
            log_last: [SendWebhookJob, *jobs, Invoices::Payments::CreateService, Utils::ActivityLog],
            no_payment: [SendWebhookJob, Utils::ActivityLog, *jobs]
          }.fetch(order)
        end

        def logged_record_ids(webhook)
          ActivityLogRecorder.logs.select { it.activity_type == webhook }.map { it.object.id }
        end

        it "publishes outside the transaction of the service, in order" do
          open_transactions = ApplicationRecord.connection.open_transactions
          result = record_publish_steps(webhook) { publish_call }

          # A log sent inside the transaction comes before the webhook.
          expect(publish_steps).to eq(expected_publish_steps(order))
          expect(transactions_at_steps).to all(eq(open_transactions))
          expect(logged_record_ids(webhook)).to eq([result.invoice.id])
        end

        if before_commit
          it "runs only the expected steps before the commit of the caller, and the others after it" do
            steps_before_commit = nil

            result = record_publish_steps(webhook) do
              ApplicationRecord.transaction do
                publish_call.tap do
                  record_publish_logs(webhook)
                  steps_before_commit = publish_steps.dup
                end
              end
            end

            expect(result).to be_success
            expect(steps_before_commit).to eq(before_commit)
            # The steps run before the commit can come from the end of the list.
            expect(publish_steps).to match_array(expected_publish_steps(order))
            expect(logged_record_ids(webhook)).to eq([result.invoice.id])
          end
        end
      end
    end
  end
end
