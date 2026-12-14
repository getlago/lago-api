# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Payments::CreateJob do
  subject(:create_job) { described_class }

  let(:payment) { create(:payment) }
  let(:result) { Integrations::Aggregator::Payments::CreateService::Result.new }

  before do
    allow(Integrations::Aggregator::Payments::CreateService).to receive(:call).and_return(result)
  end

  it "calls the aggregator create payment service" do
    described_class.perform_now(payment:)

    expect(Integrations::Aggregator::Payments::CreateService).to have_received(:call)
  end

  describe "Net::ReadTimeout retry" do
    let(:customer) { payment.customer }

    before do
      allow(Integrations::Aggregator::Payments::CreateService).to receive(:call).and_raise(Net::ReadTimeout.new)
    end

    context "when the customer syncs to QuickBooks" do
      before { create(:quickbooks_customer, customer:, integration: create(:quickbooks_integration, organization: customer.organization)) }

      it "schedules the next attempt at least 6 minutes later" do
        freeze_time do
          described_class.perform_now(payment:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          # NOTE: ActiveJob applies up to 15% positive jitter on top of the configured wait.
          expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
        end
      end
    end

    context "when the invoice is synced to QuickBooks while the customer default is Xero" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:customer) { create(:customer, organization:) }
      let(:payment) { create(:payment, payable: create(:invoice, customer:, organization:), customer:, organization:) }

      # The Xero default comes first by id, so the customer's first accounting link is not QuickBooks.
      let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }

      before do
        create(:xero_customer, id: link_ids.first, customer:, integration: create(:xero_integration, organization:))
        quickbooks_customer = create(:quickbooks_customer, id: link_ids.last, customer:, integration: create(:quickbooks_integration, organization:), is_default: false)
        create(:invoice_connection, invoice: payment.payable, category: :accounting, payment_provider_customer: nil, integration_customer: quickbooks_customer)
      end

      it "schedules the next attempt at least 6 minutes later" do
        freeze_time do
          described_class.perform_now(payment:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
        end
      end
    end

    context "when the customer syncs to Xero" do
      before { create(:xero_customer, customer:, integration: create(:xero_integration, organization: customer.organization)) }

      it "schedules the next attempt with polynomial backoff" do
        freeze_time do
          described_class.perform_now(payment:)

          retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
          expect(retry_at).to be < 1.minute.from_now.to_f
        end
      end
    end
  end

  describe "QuickBooks retry after a server error" do
    let(:customer) { payment.customer }

    before do
      create(:quickbooks_customer, customer:, integration: create(:quickbooks_integration, organization: customer.organization))
      allow(Integrations::Aggregator::Payments::CreateService).to receive(:call)
        .and_raise(LagoHttpClient::HttpError.new(502, "{}", nil))
    end

    it "schedules the next attempt at least 6 minutes later" do
      freeze_time do
        described_class.perform_now(payment:)

        retry_at = ActiveJob::Base.queue_adapter.enqueued_jobs.last[:at]
        expect(retry_at).to be_between(6.minutes.from_now.to_f, 7.minutes.from_now.to_f)
      end
    end
  end

  describe "after the last timeout attempt" do
    subject(:create_job) { described_class.new(payment:) }

    before do
      allow(Integrations::Aggregator::Payments::CreateService).to receive(:call).and_raise(Net::ReadTimeout.new)
      create_job.exception_executions = {"[Net::ReadTimeout]" => 25}
    end

    it "raises and schedules nothing" do
      expect { create_job.perform_now }.to raise_error(Net::ReadTimeout)
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to be_empty
    end
  end
end
