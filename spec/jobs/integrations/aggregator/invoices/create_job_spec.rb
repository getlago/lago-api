# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Invoices::CreateJob do
  subject(:create_job) { described_class }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:invoice, refind: true) { create(:invoice, customer:, organization:) }
  let(:result) { Integrations::Aggregator::Invoices::CreateService::Result.new }
  let(:reconcile_result) { Integrations::Aggregator::Invoices::ReconcileService::Result.new }

  before do
    allow(Integrations::Aggregator::Invoices::CreateService).to receive(:call).and_return(result)
    allow(Integrations::Aggregator::Invoices::ReconcileService).to receive(:call).and_return(reconcile_result)
  end

  context "when the invoice is a product catalog invoice" do
    let(:catalog_invoice) { create(:invoice, customer:, organization:, invoice_type: :contract) }

    it "neither looks it up upstream nor sends it" do
      described_class.perform_now(invoice: catalog_invoice, find_first: true)

      expect(Integrations::Aggregator::Invoices::ReconcileService).not_to have_received(:call)
      expect(Integrations::Aggregator::Invoices::CreateService).not_to have_received(:call)
    end
  end

  context "when find_first: true" do
    context "when ReconcileService does not find the invoice upstream" do
      it "calls ReconcileService and then CreateService" do
        described_class.perform_now(invoice:, find_first: true)

        expect(Integrations::Aggregator::Invoices::ReconcileService).to have_received(:call).with(invoice:)
        expect(Integrations::Aggregator::Invoices::CreateService).to have_received(:call).with(invoice:)
      end
    end

    context "when ReconcileService finds the invoice upstream" do
      before { reconcile_result.external_id = "12345" }

      it "skips CreateService" do
        described_class.perform_now(invoice:, find_first: true)

        expect(Integrations::Aggregator::Invoices::ReconcileService).to have_received(:call).with(invoice:)
        expect(Integrations::Aggregator::Invoices::CreateService).not_to have_received(:call)
      end
    end
  end

  context "when find_first: false" do
    context "when it is the first execution" do
      it "calls CreateService without calling ReconcileService" do
        described_class.perform_now(invoice:)

        expect(Integrations::Aggregator::Invoices::ReconcileService).not_to have_received(:call)
        expect(Integrations::Aggregator::Invoices::CreateService).to have_received(:call).with(invoice:)
      end
    end

    context "when the earlier executions were next-window throttling retries" do
      subject(:create_job) { described_class.new(invoice:) }

      before do
        create_job.executions = 2
        create_job.exception_executions = {"[BaseService::NextWindowThrottlingError]" => throttled_retries}
      end

      context "when every earlier execution was throttled" do
        let(:throttled_retries) { 2 }

        it "sends the invoice without reconciling, since no earlier attempt reached the provider" do
          create_job.perform_now

          expect(Integrations::Aggregator::Invoices::ReconcileService).not_to have_received(:call)
          expect(Integrations::Aggregator::Invoices::CreateService).to have_received(:call).with(invoice:)
        end
      end

      context "when one earlier execution reached the provider" do
        let(:throttled_retries) { 1 }

        it "reconciles first" do
          create_job.perform_now

          expect(Integrations::Aggregator::Invoices::ReconcileService).to have_received(:call).with(invoice:)
        end
      end
    end

    context "when it is a retry execution" do
      subject(:create_job) { described_class.new(invoice:) }

      before { create_job.executions = 1 }

      context "when ReconcileService does not find the invoice upstream" do
        it "calls ReconcileService and then CreateService" do
          create_job.perform_now

          expect(Integrations::Aggregator::Invoices::ReconcileService).to have_received(:call).with(invoice:)
          expect(Integrations::Aggregator::Invoices::CreateService).to have_received(:call).with(invoice:)
        end
      end

      context "when ReconcileService finds the invoice upstream" do
        before { reconcile_result.external_id = "12345" }

        it "skips CreateService" do
          create_job.perform_now

          expect(Integrations::Aggregator::Invoices::ReconcileService).to have_received(:call).with(invoice:)
          expect(Integrations::Aggregator::Invoices::CreateService).not_to have_received(:call)
        end
      end

      context "when ReconcileService fails with a retryable HTTP error" do
        let(:http_error) { LagoHttpClient::HttpError.new(500, "{}", nil) }

        before do
          allow(reconcile_result).to receive(:raise_if_error!).and_raise(http_error)
        end

        it "re-enqueues the job and does not call CreateService" do
          expect { create_job.perform_now }
            .to have_enqueued_job(described_class)
          expect(Integrations::Aggregator::Invoices::CreateService).not_to have_received(:call)
        end
      end

      context "when ReconcileService fails with a non-retryable failure" do
        before { reconcile_result.non_retryable_failure!(code: "client_error", message: "bad request") }

        it "discards the job and does not call CreateService" do
          expect { create_job.perform_now }.not_to raise_error
          expect(Integrations::Aggregator::Invoices::CreateService).not_to have_received(:call)
        end
      end
    end
  end

  describe "Net::ReadTimeout retry" do
    before do
      allow(Integrations::Aggregator::Invoices::CreateService).to receive(:call).and_raise(Net::ReadTimeout.new)
    end

    context "when the invoice is for a NetSuite integration" do
      let(:integration) { create(:netsuite_integration, organization:) }

      before { create(:netsuite_customer, integration:, customer:) }

      it "schedules the next attempt at least 6 minutes later" do
        freeze_time do
          described_class.perform_now(invoice:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          # NOTE: ActiveJob applies up to 15% positive jitter on top of the configured wait,
          # so the retry lands in [6 minutes, 6 minutes + 15%] from now.
          expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
        end
      end
    end

    context "when the invoice is for a QuickBooks integration" do
      let(:integration) { create(:quickbooks_integration, organization:) }

      before { create(:quickbooks_customer, integration:, customer:) }

      it "schedules the next attempt at least 6 minutes later" do
        freeze_time do
          described_class.perform_now(invoice:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          # NOTE: ActiveJob applies up to 15% positive jitter on top of the configured wait.
          expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
        end
      end
    end

    context "when the invoice is for a sandbox QuickBooks integration" do
      let(:integration) { create(:quickbooks_integration, organization:, sandbox: true) }

      before { create(:quickbooks_customer, integration:, customer:) }

      it "schedules the next attempt at least 6 minutes later" do
        freeze_time do
          described_class.perform_now(invoice:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          # NOTE: ActiveJob applies up to 15% positive jitter on top of the configured wait.
          expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
        end
      end
    end

    context "when the invoice is for a Xero integration" do
      let(:integration) { create(:xero_integration, organization:) }

      before { create(:xero_customer, integration:, customer:) }

      it "schedules the next attempt with polynomial backoff" do
        freeze_time do
          described_class.perform_now(invoice:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          # NOTE: First polynomial retry is ~3s (1**4 + 2) plus up to 15% jitter; well under a minute.
          expect(retry_at).to be < 1.minute.from_now.to_f
        end
      end
    end

    context "when the invoice snapshotted a NetSuite connection and the customer's first and default link is Xero" do
      let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }

      before do
        create(:xero_customer, id: link_ids.first, integration: create(:xero_integration, organization:), customer:)
        netsuite_customer = create(:netsuite_customer, id: link_ids.last, integration: create(:netsuite_integration, organization:), customer:, is_default: false)
        create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: netsuite_customer)
      end

      it "schedules the next attempt with the delay of the customer's first provider" do
        freeze_time do
          described_class.perform_now(invoice:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          # NOTE: First polynomial retry is ~3s (1**4 + 2) plus up to 15% jitter; well under a minute.
          expect(retry_at).to be < 1.minute.from_now.to_f
        end
      end

      context "with multi_connection" do
        before { invoice.organization.enable_feature_flag!(:multi_connection) }

        it "schedules the next attempt with the delay of the snapshotted provider" do
          freeze_time do
            described_class.perform_now(invoice:)

            retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
            # NOTE: ActiveJob applies up to 15% positive jitter on top of the configured wait.
            expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
          end
        end
      end
    end
  end

  describe "uniqueness under the real lock manager" do
    let(:locked_invoice) { create(:invoice, customer:, organization:) }

    around do |example|
      # The suite runs in test_mode!, where locks are no-ops. Redis is shared and the lock
      # TTL is long, so every lock taken here is released before test mode is restored.
      ActiveJob::Uniqueness.reset_manager!
      begin
        example.run
      ensure
        ActiveJob::Uniqueness.unlock!(job_class_name: described_class.name)
        ActiveJob::Uniqueness.test_mode!
      end
    end

    def manual_sync
      Integrations::Aggregator::Invoices::CreateService.call_async(invoice: locked_invoice, find_first: true)
    end

    context "when the invoice is for a QuickBooks integration" do
      let(:integration) { create(:quickbooks_integration, organization:) }

      before { create(:quickbooks_customer, integration:, customer:) }

      it "drops the manual sync while the automatic create is locked" do
        expect do
          described_class.perform_later(invoice: locked_invoice)
          manual_sync
        end.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
      end

      it "runs the manual sync once the automatic create has finished" do
        perform_enqueued_jobs { described_class.perform_later(invoice: locked_invoice) }

        expect { manual_sync }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
      end

      context "when the automatic create was discarded with a non-retryable failure" do
        before { result.non_retryable_failure!(code: "invalid_mapping", message: "Invalid mapping") }

        it "releases the lock, so the manual sync runs" do
          perform_enqueued_jobs { described_class.perform_later(invoice: locked_invoice) }

          expect { manual_sync }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
        end
      end
    end

    context "when the invoice is for a NetSuite integration" do
      let(:integration) { create(:netsuite_integration, organization:) }

      before { create(:netsuite_customer, integration:, customer:) }

      it "enqueues both jobs" do
        expect do
          described_class.perform_later(invoice: locked_invoice)
          manual_sync
        end.to change { enqueued_jobs.count }.by(2) # rubocop:disable RSpec/ExpectChange
      end
    end

    context "when the invoice is for a Xero integration" do
      let(:integration) { create(:xero_integration, organization:) }

      before { create(:xero_customer, integration:, customer:) }

      it "drops the manual sync while the automatic create is locked" do
        expect do
          described_class.perform_later(invoice: locked_invoice)
          manual_sync
        end.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
      end
    end
  end

  context "when a QuickBooks invoice waits for a credit memo" do
    let(:failure) { Integrations::Aggregator::BasePayload::Failure.new(nil, code: "credit_note_missing") }
    let(:service) { instance_double(Integrations::Aggregator::Invoices::CreateService, deliver_credit_note_missing_webhook: nil) }

    before do
      allow(Integrations::Aggregator::Invoices::CreateService).to receive(:call).and_raise(failure)
      allow(Integrations::Aggregator::Invoices::CreateService).to receive(:new).with(invoice:).and_return(service)
    end

    it "retries later without a webhook" do
      expect { described_class.perform_now(invoice:) }.to have_enqueued_job(described_class).with(invoice:)

      expect(service).not_to have_received(:deliver_credit_note_missing_webhook)
    end

    context "when the retries run out" do
      subject(:create_job) { described_class.new(invoice:) }

      before { create_job.exception_executions = {"[Integrations::Aggregator::BasePayload::Failure]" => 9} }

      it "sends the error webhook and stops" do
        expect { create_job.perform_now }.not_to have_enqueued_job(described_class)

        expect(service).to have_received(:deliver_credit_note_missing_webhook)
      end
    end
  end
end
