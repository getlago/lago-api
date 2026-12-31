# frozen_string_literal: true

# The host group defines `publish_call` (the call of the service, returning its result),
# `organization` and `customer` (the customer of the invoice).
# `log_after_commit` is false for a service that produces the log inside its own `after_commit` block.
# `order` adds an example on the full order of the steps and on the transaction of the service: `:payment_last`,
# `:log_last` when the activity log comes after the payment, or `:no_payment` for a service that requests no payment.
# `payment: false` only leaves out the "requests a payment" example, so it can go with `order: :payment_last`.
# `before_commit`, used with `order`, is passed to "publishes an invoice in order".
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
      jobs = [
        Invoices::GenerateDocumentsJob,
        Integrations::Aggregator::Invoices::CreateJob,
        Integrations::Aggregator::Invoices::Hubspot::CreateJob
      ]
      steps = {
        payment_last: [SendWebhookJob, Utils::ActivityLog, *jobs, Invoices::Payments::CreateService],
        log_last: [SendWebhookJob, *jobs, Invoices::Payments::CreateService, Utils::ActivityLog],
        no_payment: [SendWebhookJob, Utils::ActivityLog, *jobs]
      }.fetch(order)

      it_behaves_like "publishes an invoice in order", webhook:, steps:, before_commit:
    end
  end
end

# Checks the full order of the publish steps, and which of them run inside a transaction of the service.
# The host group defines `publish_call`, `organization` and `customer` as above, and `published_invoice` when
# the result of the service has no invoice.
# `steps` lists the job classes, `Utils::ActivityLog` for the log and `Invoices::Payments::CreateService` for the
# payment request. Every enqueued job is recorded, so one that is missing from `steps` fails the example. Only the jobs
# of `ignored_jobs` and the webhooks of another type are left out.
# `in_transaction` lists the steps that run before the commit of the service.
# `before_commit` adds an example that calls the service inside a transaction of the caller. It lists the steps that run
# before the commit of that transaction: `[]` for a service that defers every step. The other steps must run after the
# commit.
RSpec.shared_examples "publishes an invoice in order" do |webhook:, steps:, in_transaction: [], before_commit: nil|
  let(:publish_steps) { [] }
  let(:transactions_at_steps) { [] }
  let(:publish_webhook) { webhook }
  let(:published_invoice) { publish_call.invoice }
  let(:ignored_jobs) do
    [
      # Syncs the refresh of a draft, before its finalization.
      Integrations::Aggregator::Invoices::Hubspot::UpdateJob,
      # Sync and bill the subscription that the payment of the invoice activates, not the invoice.
      Integrations::Aggregator::Subscriptions::Hubspot::CreateJob,
      Subscriptions::ActivationRules::BillCurrentPeriodJob
    ]
  end

  before do
    accounting_integration = create(:netsuite_integration, organization:, sync_invoices: true)
    create(:netsuite_customer, integration: accounting_integration, customer:)
    hubspot_integration = create(:hubspot_integration, organization:, sync_invoices: true)
    create(:hubspot_customer, integration: hubspot_integration, customer:)

    allow(Invoices::Payments::CreateService).to receive(:call_async) do
      record_publish_step(Invoices::Payments::CreateService)
    end
    # Called when the log is sent, so after the commit for a log of `produce_after_commit`.
    allow(ActivityLogRecorder).to receive(:record).and_wrap_original do |original, log|
      original.call(log)
      record_publish_step(Utils::ActivityLog) if log.activity_type == publish_webhook
    end
  end

  # Records a step with the number of transactions open at that time.
  def record_publish_step(step)
    publish_steps << step
    transactions_at_steps << [step, ApplicationRecord.connection.open_transactions]
  end

  def record_publish_steps(&)
    recorder = lambda do |*, payload|
      (payload[:jobs] || [payload[:job]]).each do |job|
        next if ignored_jobs.include?(job.class)
        next if job.is_a?(SendWebhookJob) && job.arguments.first != publish_webhook

        record_publish_step(job.class)
      end
    end

    # The setup of a host can publish another invoice.
    ActivityLogRecorder.reset
    # A delayed job and `perform_all_later` have their own notifications.
    ActiveSupport::Notifications.subscribed(recorder, /\Aenqueue(_at|_all)?\.active_job\z/, &)
  end

  def logged_record_ids
    ActivityLogRecorder.logs.select { it.activity_type == publish_webhook }.map { it.object.id }
  end

  it "publishes each step in order, inside or outside the transaction as expected" do
    open_transactions = ApplicationRecord.connection.open_transactions
    record_publish_steps { publish_call }
    steps_in_transaction = transactions_at_steps.filter_map { |step, count| step if count > open_transactions }

    expect(publish_steps).to eq(steps)
    expect(steps_in_transaction).to eq(in_transaction)
    expect(logged_record_ids).to eq([published_invoice.id])
  end

  if before_commit
    it "runs only the expected steps before the commit of the caller, and the others after it" do
      steps_before_commit = nil

      result = record_publish_steps do
        ApplicationRecord.transaction do
          publish_call.tap { steps_before_commit = publish_steps.dup }
        end
      end

      expect(result).to be_success
      expect(steps_before_commit).to eq(before_commit)
      # The steps run before the commit can come from the end of the list.
      expect(publish_steps).to match_array(steps)
      expect(logged_record_ids).to eq([published_invoice.id])
    end
  end
end
