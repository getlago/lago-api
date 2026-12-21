# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::CommitJob do
  subject(:job) { described_class.new }

  let(:invoice) { create(:invoice, :finalized) }
  let(:service_result) { BaseService::Result.new }

  describe "#perform" do
    before do
      allow(Integrations::Fonoa::Taxes::CommitService).to receive(:call!).with(invoice:).and_return(service_result)
    end

    it "calls the commit service" do
      job.perform(invoice)

      expect(Integrations::Fonoa::Taxes::CommitService).to have_received(:call!).with(invoice:)
    end
  end

  describe "retries" do
    include ActiveJob::TestHelper

    before do
      allow(Integrations::Fonoa::Taxes::CommitService).to receive(:call!)
        .and_raise(Integrations::Fonoa::Taxes::CommitPendingError, "Fonoa still answers calculated")
    end

    it "retries a pending commit" do
      expect { described_class.perform_now(invoice) }
        .to have_enqueued_job(described_class).with(invoice)
    end

    context "when the invoice lock is held" do
      before do
        allow(Integrations::Fonoa::Taxes::CommitService).to receive(:call!)
          .and_raise(BaseLockService::FailedToAcquireLock, "Failed to acquire lock")
      end

      it "retries the commit" do
        expect { described_class.perform_now(invoice) }
          .to have_enqueued_job(described_class).with(invoice)
      end
    end

    context "when Fonoa is unavailable" do
      before do
        allow(Integrations::Fonoa::Taxes::CommitService).to receive(:call!)
          .and_raise(Integrations::Fonoa::TransientError.new("Fonoa answered HTTP 503", http_status: 503))
      end

      it "retries the commit" do
        expect { described_class.perform_now(invoice) }
          .to have_enqueued_job(described_class).with(invoice)
      end
    end

    it "records a commit_failed tax error and raises once the attempts run out" do
      # perform_enqueued_jobs wraps the error raised by the last attempt.
      expect { perform_enqueued_jobs(only: described_class) { described_class.perform_later(invoice) } }
        .to raise_error(Minitest::UnexpectedError) { |e| expect(e.error).to be_a(Integrations::Fonoa::Taxes::CommitPendingError) }

      error = invoice.error_details.tax_error.sole
      expect(error.details).to eq("tax_error" => "commit_failed", "tax_error_message" => "Fonoa still answers calculated")
    end

    context "when the invoice holds a Fonoa calculation" do
      let(:integration) { create(:fonoa_integration, organization: invoice.organization) }

      before do
        create(:integration_resource, integration:, organization: invoice.organization, syncable: invoice, resource_type: :invoice, external_id: "calc_1")
      end

      it "sends the provider error webhook once the attempts run out" do
        expect { perform_enqueued_jobs(only: described_class) { described_class.perform_later(invoice) } }
          .to raise_error(Minitest::UnexpectedError)

        expect(SendWebhookJob).to have_been_enqueued.with(
          "customer.tax_provider_error",
          invoice.customer,
          provider: "fonoa",
          provider_code: integration.code,
          provider_error: {message: "Fonoa still answers calculated", error_code: "commit_failed"}
        )
      end
    end

    context "when the provider keeps throttling" do
      before do
        allow(Integrations::Fonoa::Taxes::CommitService).to receive(:call!)
          .and_raise(BaseService::ThrottlingError.new(provider_name: "fonoa"))
      end

      it "records a commit_failed tax error and raises once the attempts run out" do
        expect { perform_enqueued_jobs(only: described_class) { described_class.perform_later(invoice) } }
          .to raise_error(Minitest::UnexpectedError) { |e| expect(e.error).to be_a(BaseService::ThrottlingError) }

        expect(invoice.error_details.tax_error.sole.details).to include("tax_error" => "commit_failed")
      end
    end

    context "when the last attempt runs out" do
      # The last attempt runs outside an enqueue: an inline perform raising inside `perform_later` is
      # unlocked by the enqueue callback of the gem, which would hide whether the job released the lock.
      let(:last_attempt) { described_class.new(invoice) }

      around do |example|
        ActiveJob::Uniqueness.reset_manager!
        example.run
        described_class.unlock!(invoice)
        ActiveJob::Uniqueness.test_mode!
      end

      before do
        last_attempt.lock_strategy.lock(resource: last_attempt.lock_key, ttl: 60_000)
        # 5 of the 6 attempts are already used.
        retried = [Integrations::Fonoa::Taxes::CommitPendingError, Integrations::Fonoa::TransientError]
        last_attempt.exception_executions = {retried.to_s => 5}
      end

      it "releases the uniqueness lock" do
        expect { last_attempt.perform_now }.to raise_error(Integrations::Fonoa::Taxes::CommitPendingError)

        expect { described_class.perform_later(invoice) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
      end
    end
  end
end
