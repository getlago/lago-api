# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::CreditNotes::CreateJob do
  subject(:create_job) { described_class }

  let(:credit_note) { create(:credit_note) }
  let(:customer) { credit_note.customer }
  let(:result) { Integrations::Aggregator::CreditNotes::CreateService::Result.new }

  before do
    allow(Integrations::Aggregator::CreditNotes::CreateService).to receive(:call).and_return(result)
  end

  def retry_at
    ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
  end

  it "calls the aggregator create credit_note service" do
    described_class.perform_now(credit_note:)

    expect(Integrations::Aggregator::CreditNotes::CreateService).to have_received(:call)
  end

  context "when the customer syncs to a QuickBooks sandbox" do
    before do
      integration = create(:quickbooks_integration, organization: customer.organization)
      integration.update!(sandbox: true)
      create(:quickbooks_customer, customer:, integration:)
    end

    [Net::ReadTimeout.new, LagoHttpClient::HttpError.new(502, "{}", nil)].each do |error|
      it "retries a #{error.class} at least 6 minutes later" do
        allow(Integrations::Aggregator::CreditNotes::CreateService).to receive(:call).and_raise(error)

        freeze_time do
          described_class.perform_now(credit_note:)

          # NOTE: ActiveJob applies up to 15% positive jitter on top of the configured wait.
          expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
        end
      end
    end
  end

  context "when the invoice is synced to QuickBooks while the customer default is Xero" do
    let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
    let(:customer) { create(:customer, organization:) }
    let(:credit_note) { create(:credit_note, customer:, invoice: create(:invoice, customer:, organization:)) }

    before do
      create(:xero_customer, customer:, integration: create(:xero_integration, organization:))
      quickbooks_customer = create(:quickbooks_customer, customer:, integration: create(:quickbooks_integration, organization:), is_default: false)
      create(:invoice_connection, invoice: credit_note.invoice, category: :accounting, payment_provider_customer: nil, integration_customer: quickbooks_customer)
    end

    it "retries a server error at least 6 minutes later" do
      allow(Integrations::Aggregator::CreditNotes::CreateService).to receive(:call)
        .and_raise(LagoHttpClient::HttpError.new(502, "{}", nil))

      freeze_time do
        described_class.perform_now(credit_note:)

        expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
      end
    end
  end

  context "when the customer syncs to Xero" do
    before { create(:xero_customer, customer:, integration: create(:xero_integration, organization: customer.organization)) }

    it "retries a server error with polynomial backoff" do
      allow(Integrations::Aggregator::CreditNotes::CreateService).to receive(:call)
        .and_raise(LagoHttpClient::HttpError.new(502, "{}", nil))

      freeze_time do
        described_class.perform_now(credit_note:)

        expect(retry_at).to be < 1.minute.from_now.to_f
      end
    end

    it "does not retry a read timeout" do
      allow(Integrations::Aggregator::CreditNotes::CreateService).to receive(:call).and_raise(Net::ReadTimeout.new)

      expect { described_class.perform_now(credit_note:) }.to raise_error(Net::ReadTimeout)
    end
  end
end
