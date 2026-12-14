# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Invoices::VoidJob do
  let(:invoice) { create(:invoice, status: :voided) }

  it "voids the invoice in the accounting integration" do
    allow(Integrations::Aggregator::Invoices::VoidService).to receive(:call!)

    described_class.perform_now(invoice:)

    expect(Integrations::Aggregator::Invoices::VoidService).to have_received(:call!).with(invoice:)
  end

  it "drops a void QuickBooks refused, without a retry" do
    allow(Integrations::Aggregator::Invoices::VoidService).to receive(:call!)
      .and_raise(BaseService::NonRetryableFailure.new(BaseResult.new, code: "Validation error", error_message: "refused"))

    expect { described_class.perform_now(invoice:) }.not_to raise_error
    expect(described_class).not_to have_been_enqueued
  end

  [LagoHttpClient::HttpError.new(503, "{}", nil), Net::ReadTimeout.new].each do |error|
    context "when the void fails with #{error.class}" do
      before { allow(Integrations::Aggregator::Invoices::VoidService).to receive(:call!).and_raise(error) }

      it "retries it" do
        described_class.perform_now(invoice:)

        expect(described_class).to have_been_enqueued.with(invoice:)
      end

      it "sends the error webhook once the retries run out" do
        webhook = instance_double(Integrations::Aggregator::Invoices::VoidService, deliver_void_failed_webhook: nil)
        allow(Integrations::Aggregator::Invoices::VoidService).to receive(:new).with(invoice:).and_return(webhook)

        job = described_class.new(invoice:)
        job.exception_executions = {[error.class].to_s => 10}
        job.perform_now

        expect(webhook).to have_received(:deliver_void_failed_webhook)
        expect(described_class).not_to have_been_enqueued
      end
    end
  end
end
