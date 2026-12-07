# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Invoices::VoidJob do
  let(:invoice) { create(:invoice, status: :voided) }

  it "voids the invoice in the accounting integration" do
    allow(Integrations::Aggregator::Invoices::VoidService).to receive(:call!)

    described_class.perform_now(invoice:)

    expect(Integrations::Aggregator::Invoices::VoidService).to have_received(:call!).with(invoice:)
  end

  it "drops a void QuickBooks refused" do
    allow(Integrations::Aggregator::Invoices::VoidService).to receive(:call!)
      .and_raise(BaseService::NonRetryableFailure.new(BaseResult.new, code: "Validation error", error_message: "refused"))

    expect { described_class.perform_now(invoice:) }.not_to raise_error
  end
end
