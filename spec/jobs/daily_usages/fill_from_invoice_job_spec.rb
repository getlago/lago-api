# frozen_string_literal: true

require "rails_helper"

RSpec.describe DailyUsages::FillFromInvoiceJob do
  subject(:compute_job) { described_class }

  let(:subscription) { create(:subscription) }
  let(:invoice) { create(:invoice, :subscription, subscriptions: [subscription]) }

  let(:result) { DailyUsages::FillFromInvoiceService::Result.new }

  describe ".perform" do
    it "delegates its logic to the DailyUsages::FillFromInvoiceService" do
      allow(DailyUsages::FillFromInvoiceService).to receive(:call)
        .with(invoice:, subscriptions: [subscription])
        .and_return(result)

      compute_job.perform_now(invoice:, subscriptions: [subscription])

      expect(DailyUsages::FillFromInvoiceService).to have_received(:call)
        .with(invoice:, subscriptions: [subscription]).once
    end
  end

  context "when the database raises an error" do
    it "retries the job" do
      allow(DailyUsages::FillFromInvoiceService).to receive(:call)
        .and_raise(ActiveRecord::StatementInvalid.new("PG::ConnectionBad"))

      expect { compute_job.perform_now(invoice:, subscriptions: [subscription]) }
        .to have_enqueued_job(described_class).with(invoice:, subscriptions: [subscription])
    end
  end
end
