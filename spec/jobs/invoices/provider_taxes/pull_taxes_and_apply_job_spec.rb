# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::ProviderTaxes::PullTaxesAndApplyJob do
  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, customer:) }

  let(:result) { Invoices::ProviderTaxes::PullTaxesAndApplyService::Result.new }

  before do
    allow(Invoices::ProviderTaxes::PullTaxesAndApplyService).to receive(:call)
      .with(invoice:)
      .and_return(result)
  end

  it "calls successfully the service" do
    described_class.perform_now(invoice:)

    expect(Invoices::ProviderTaxes::PullTaxesAndApplyService).to have_received(:call)
  end

  describe "unique" do
    it "has unique :until_executed constraint" do
      expect(described_class.lock_strategy_class).to eq(ActiveJob::Uniqueness::Strategies::UntilExecuted)
    end
  end

  describe "retry_on" do
    [
      [BaseLockService::FailedToAcquireLock.new("customer-1-prepaid_credit"), 25],
      [ActiveRecord::StaleObjectError.new("Attempted to update a stale object: Wallet."), 25],
      [Sequenced::SequenceError.new("Unable to acquire lock on the database"), 15],
      [BaseService::ThrottlingError.new, 25],
      [LagoHttpClient::HttpError.new(401, "body", "uri"), 6],
      [OpenSSL::SSL::SSLError.new("OpenSSL::SSL::SSLError"), 6],
      [Net::ReadTimeout.new("Net::ReadTimeout"), 6],
      [Net::OpenTimeout.new("Net::OpenTimeout"), 6],
      [Integrations::Aggregator::BadGatewayError.new("body", "uri"), 6],
      [Integrations::Aggregator::RequestLimitError.new(LagoHttpClient::HttpError.new(429, "limit", "uri")), 6],
      [Integrations::Aggregator::OutOfMemoryError.new, 6],
      [Integrations::Aggregator::TaskInProgressError.new, 6],
      [Integrations::Aggregator::TaskExpiredError.new, 6],
      [Integrations::Aggregator::OrchestratorFailureError.new, 6],
      [Integrations::Aggregator::ServerContentionError.new, 6],
      [Integrations::Aggregator::TimeoutError.new, 6],
      [Integrations::Fonoa::TransientError.new("Fonoa answered HTTP 503", http_status: 503), 6]
    ].each do |error, attempts|
      error_class = error.class

      context "when a #{error_class} error is raised" do
        before do
          allow(Invoices::ProviderTaxes::PullTaxesAndApplyService).to receive(:call).and_raise(error)
        end

        it "raises a #{error_class.name} error and retries" do
          assert_performed_jobs(attempts, only: [described_class]) do
            expect do
              described_class.perform_later(invoice:)
            end.to raise_error(error_class)
          end
        end
      end
    end
  end

  describe "after_discard" do
    let(:integration) { create(:anrok_integration, organization:) }
    let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
    let(:tax_status) { :pending }
    let(:invoice) { create(:invoice, :credit_purchase, :open, organization:, customer:, tax_status:) }
    let(:wallet_transaction) do
      create(
        :catalog_wallet_transaction,
        :pending,
        organization:,
        catalog_wallet:,
        invoice:,
        purchase_amount_cents: 8_000,
        credit_amount_cents: 10_000
      )
    end
    let(:error) { LagoHttpClient::HttpError.new(503, "Service Unavailable", "https://api.nango.dev/action/trigger") }
    let(:attempts) { 6 }

    before do
      integration_customer
      wallet_transaction
      allow(Invoices::ProviderTaxes::PullTaxesAndApplyService).to receive(:call).and_raise(error)
      allow(Sentry).to receive(:capture_exception)
    end

    def perform_until_discarded
      assert_performed_jobs(attempts, only: [described_class]) do
        expect { described_class.perform_later(invoice:) }.to raise_error(error.class, error.message)
      end
    end

    shared_examples "a purchase closed by the fallback" do
      it "closes the purchase and fails the entry" do
        freeze_time do
          expect { perform_until_discarded }.not_to change { catalog_wallet.reload.balance_cents }.from(5_000)

          expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed")
          expect(invoice.error_details.tax_error.map(&:details)).to eq(
            [
              {
                "tax_error" => "tax_provider_unavailable",
                "tax_error_message" => "Taxes could not be computed for this credit purchase."
              }
            ]
          )
          expect(wallet_transaction.reload).to have_attributes(status: "failed", failed_at: Time.current)
        end
      end

      it "sends the tax provider error webhook once" do
        perform_until_discarded
        perform_enqueued_jobs(only: SendWebhookJob)

        expect(Webhook.where(webhook_type: "customer.tax_provider_error").sole.payload).to eq(
          "webhook_type" => "customer.tax_provider_error",
          "object_type" => "tax_provider_customer_error",
          "organization_id" => organization.id,
          "tax_provider_customer_error" => {
            "lago_customer_id" => customer.id,
            "external_customer_id" => customer.external_id,
            "tax_provider" => "anrok",
            "tax_provider_code" => integration.code,
            "provider_error" => {"message" => "Taxes could not be computed for this credit purchase.", "error_code" => "tax_provider_unavailable"}
          }
        )
      end
    end

    shared_examples "an invoice left to the dead jobs" do
      it "changes nothing" do
        expect { perform_until_discarded }
          .to not_change { invoice.reload.attributes }
          .and not_change(ErrorDetail, :count)

        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    context "when the provider stays unreachable" do
      it_behaves_like "a purchase closed by the fallback"
    end

    context "when the provider answers before the retries run out" do
      before do
        calls = 0
        allow(Invoices::ProviderTaxes::PullTaxesAndApplyService).to receive(:call) do
          calls += 1
          raise error if calls < attempts

          result
        end
      end

      it "keeps the purchase waiting" do
        expect do
          assert_performed_jobs(attempts, only: [described_class]) { described_class.perform_later(invoice:) }
        end.not_to change(ErrorDetail, :count)

        expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
        expect(wallet_transaction.reload).to be_pending
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    context "when the Lago limiter keeps throttling" do
      let(:error) { BaseService::ThrottlingError.new(provider_name: "anrok") }
      let(:attempts) { 25 }

      it_behaves_like "a purchase closed by the fallback"
    end

    context "when an error without retry is raised" do
      let(:error) { StandardError.new("unexpected answer") }
      let(:attempts) { 1 }

      it_behaves_like "a purchase closed by the fallback"
    end

    context "when the last attempt failed after changing the invoice" do
      let(:error) { StandardError.new("deadlock") }
      let(:attempts) { 1 }

      before do
        allow(Invoices::ProviderTaxes::PullTaxesAndApplyService).to receive(:call) do |invoice:|
          invoice.taxes_amount_cents = 800
          raise error
        end
      end

      it_behaves_like "a purchase closed by the fallback"
    end

    context "when the tax integration link was removed" do
      let(:integration_customer) { nil }
      let(:error) { BaseService::FailedResult.new(nil, "integration_customer_not_found") }
      let(:attempts) { 1 }

      before do
        allow(Invoices::ProviderTaxes::PullTaxesAndApplyService).to receive(:call).and_call_original
      end

      it "closes the purchase" do
        perform_until_discarded

        expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed")
        expect(wallet_transaction.reload).to be_failed
      end

      it "sends the webhook without a provider" do
        perform_until_discarded
        perform_enqueued_jobs(only: SendWebhookJob)

        expect(Webhook.where(webhook_type: "customer.tax_provider_error").sole.payload).to eq(
          "webhook_type" => "customer.tax_provider_error",
          "object_type" => "tax_provider_customer_error",
          "organization_id" => organization.id,
          "tax_provider_customer_error" => {
            "lago_customer_id" => customer.id,
            "external_customer_id" => customer.external_id,
            "tax_provider" => nil,
            "tax_provider_code" => nil,
            "provider_error" => {"message" => "Taxes could not be computed for this credit purchase.", "error_code" => "tax_provider_unavailable"}
          }
        )
      end
    end

    context "when the invoice is a subscription invoice" do
      let(:invoice) { create(:invoice, :subscription, organization:, customer:, status: :pending, tax_status: :pending) }
      let(:wallet_transaction) { nil }

      it_behaves_like "an invoice left to the dead jobs"

      it "keeps its taxes pending" do
        perform_until_discarded

        expect(invoice.reload.tax_status).to eq("pending")
      end
    end

    context "when the worker shuts down" do
      let(:error) { Sidekiq::Shutdown.new }
      let(:attempts) { 1 }

      it "keeps the purchase waiting for the requeued job" do
        expect { perform_until_discarded }.not_to change(ErrorDetail, :count)

        expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
        expect(wallet_transaction.reload).to be_pending
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    context "when the purchase taxes already succeeded" do
      let(:tax_status) { :succeeded }

      it_behaves_like "an invoice left to the dead jobs"

      it "keeps the entry pending" do
        perform_until_discarded

        expect(wallet_transaction.reload).to be_pending
      end
    end

    context "when the invoice no longer exists" do
      let(:invoice) { create(:invoice, organization:, customer:) }
      let(:wallet_transaction) { nil }
      let(:attempts) { 1 }

      before do
        described_class.perform_later(invoice:)
        Invoice.where(id: invoice.id).delete_all
      end

      it "raises the deserialization error without closing anything" do
        expect { perform_enqueued_jobs(only: described_class) }.to raise_error(ActiveJob::DeserializationError)
        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Sentry).not_to have_received(:capture_exception).with(kind_of(StandardError))
      end
    end

    context "when the purchase cannot be closed" do
      let(:wallet_transaction) { nil }

      it "reports the close failure and still raises the job error" do
        expect { perform_until_discarded }.not_to change { invoice.reload.attributes }

        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Sentry).to have_received(:capture_exception).with(an_instance_of(BaseService::NotFoundFailure)).once
      end
    end
  end
end
