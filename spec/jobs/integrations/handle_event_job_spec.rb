# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::HandleEventJob do
  subject(:perform) { described_class.perform_now("invoice_finalized", invoice, integration_customer) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:invoice) { create(:invoice, customer:, organization:, status: :finalized) }

  let(:integration_customer) { create(:xero_customer, customer:, integration: create(:xero_integration, organization:)) }
  let(:result) { Integrations::Sync::BaseService::Result.new }

  before { allow(Integrations::Xero::Invoices::CreateService).to receive(:call).and_return(result) }

  it "runs the handler the integration registered for the event" do
    perform

    expect(Integrations::Xero::Invoices::CreateService).to have_received(:call).with(record: invoice, link: integration_customer)
  end

  context "when the integration does not subscribe to the event" do
    let(:integration_customer) { create(:anrok_customer, customer:, integration: create(:anrok_integration, organization:)) }

    it "does nothing" do
      expect { perform }.not_to raise_error

      expect(Integrations::Xero::Invoices::CreateService).not_to have_received(:call)
    end
  end

  context "when the provider refuses the record" do
    before { result.non_retryable_failure!(code: "Validation error", message: "Account code is missing") }

    it "discards the job without a retry" do
      expect { perform }.not_to have_enqueued_job(described_class)
    end
  end

  context "when the provider fails in a way another attempt can fix" do
    before do
      allow(Integrations::Xero::Invoices::CreateService).to receive(:call)
        .and_raise(Lago::Integrations::Errors::Transient.new(code: "bad_gateway"))
    end

    it "retries the job" do
      expect { perform }.to have_enqueued_job(described_class).with("invoice_finalized", invoice, integration_customer)
    end
  end

  context "when the provider rate limit is reached" do
    before do
      allow(Integrations::Xero::Invoices::CreateService).to receive(:call)
        .and_raise(Lago::Integrations::Errors::Throttled.new(code: "SSS_REQUEST_LIMIT_EXCEEDED"))
    end

    it "retries the job" do
      expect { perform }.to have_enqueued_job(described_class)
    end
  end
end
