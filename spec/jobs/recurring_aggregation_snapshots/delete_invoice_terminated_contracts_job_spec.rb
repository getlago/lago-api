# frozen_string_literal: true

require "rails_helper"

RSpec.describe RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob do
  let(:invoice) { create(:invoice, invoice_type: :contract) }

  before { allow(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsService).to receive(:call!) }

  it "deletes the snapshots of the invoice's terminated contracts" do
    described_class.perform_now(invoice)

    expect(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsService).to have_received(:call!).with(invoice:)
  end

  [ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled, ActiveRecord::Deadlocked].each do |error|
    it "retries on #{error}" do
      allow(RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsService).to receive(:call!).and_raise(error)

      expect { described_class.perform_now(invoice) }.to have_enqueued_job(described_class).with(invoice)
    end
  end
end
