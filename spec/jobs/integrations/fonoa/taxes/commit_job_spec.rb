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

    it "records a commit_failed tax error and raises once the attempts run out" do
      # perform_enqueued_jobs wraps the error raised by the last attempt.
      expect { perform_enqueued_jobs { described_class.perform_later(invoice) } }
        .to raise_error(Minitest::UnexpectedError) { |e| expect(e.error).to be_a(Integrations::Fonoa::Taxes::CommitPendingError) }

      error = invoice.error_details.tax_error.sole
      expect(error.details).to eq("tax_error" => "commit_failed", "tax_error_message" => "Fonoa still answers calculated")
    end

    context "when the provider keeps throttling" do
      before do
        allow(Integrations::Fonoa::Taxes::CommitService).to receive(:call!)
          .and_raise(BaseService::ThrottlingError.new(provider_name: "fonoa"))
      end

      it "records a commit_failed tax error and raises once the attempts run out" do
        expect { perform_enqueued_jobs { described_class.perform_later(invoice) } }
          .to raise_error(Minitest::UnexpectedError) { |e| expect(e.error).to be_a(BaseService::ThrottlingError) }

        expect(invoice.error_details.tax_error.sole.details).to include("tax_error" => "commit_failed")
      end
    end
  end
end
