# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Invoices::VoidService do
  subject(:service_call) { described_class.call(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:integration) { create(:quickbooks_integration, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:, status: :voided) }
  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:limiter) { instance_double(Throttling::Base, check: true) }
  let(:headers) do
    {
      "Connection-Id" => "quickbooks-test-connection",
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => "quickbooks"
    }
  end
  let(:void_request) { {action_name: "quickbooks-void-invoice", input: {id: "145"}} }

  before do
    integration.update!(sync_invoices: true)
    create(:quickbooks_customer, integration:, customer:)
    create(:integration_resource, integration:, syncable: invoice, resource_type: :invoice, external_id: "145")

    allow(LagoHttpClient::Client).to receive(:new)
      .with("https://api.nango.dev/action/trigger", retries_on: [OpenSSL::SSL::SSLError])
      .and_return(lago_client)
    allow(lago_client).to receive(:post_with_response).and_return(instance_double(Net::HTTPOK, body: "{}"))
    allow(Throttling).to receive(:for).and_call_original
    allow(Throttling).to receive(:for).with(:quickbooks).and_return(limiter)
  end

  it "voids the QuickBooks invoice linked to the Lago invoice" do
    result = service_call

    expect(result).to be_success
    expect(result.external_id).to eq("145")
    expect(lago_client).to have_received(:post_with_response).with(void_request, headers).once
  end

  context "when the invoice is not in QuickBooks" do
    before { IntegrationResource.delete_all }

    it "sends nothing" do
      expect(service_call).to be_success
      expect(lago_client).not_to have_received(:post_with_response)
    end
  end

  context "when invoice sync is turned off" do
    before { integration.update!(sync_invoices: false) }

    it "sends nothing" do
      expect(service_call).to be_success
      expect(lago_client).not_to have_received(:post_with_response)
    end
  end

  context "when the invoice is not voided" do
    let(:invoice) { create(:invoice, customer:, organization:, status: :finalized) }

    it "sends nothing" do
      expect(service_call).to be_success
      expect(lago_client).not_to have_received(:post_with_response)
    end
  end

  context "when the void created credit notes" do
    let(:invoice) { create(:invoice, customer:, organization:, status: :voided, voided_at: 1.minute.ago) }

    before { create(:credit_note, invoice:, customer:, credit_status: :voided) }

    it "leaves the QuickBooks invoice open, as its credit notes sync as credit memos" do
      expect(service_call).to be_success
      expect(lago_client).not_to have_received(:post_with_response)
    end
  end

  context "when a credit note was issued before the void" do
    let(:invoice) { create(:invoice, customer:, organization:, status: :voided, voided_at: 1.minute.ago) }

    before { create(:credit_note, invoice:, customer:, created_at: 1.day.ago) }

    it "voids the QuickBooks invoice" do
      expect(service_call).to be_success
      expect(lago_client).to have_received(:post_with_response).with(void_request, headers).once
    end
  end

  context "when the customer is on Xero" do
    let(:integration) { create(:xero_integration, organization:) }

    before do
      IntegrationCustomers::BaseCustomer.delete_all
      create(:xero_customer, integration:, customer:)
    end

    it "sends nothing" do
      expect(service_call).to be_success
      expect(lago_client).not_to have_received(:post_with_response)
    end
  end

  context "when QuickBooks refuses the void" do
    let(:fault) { File.read(Rails.root.join("spec/fixtures/integration_aggregator/invoices/quickbooks_fault_response.json")) }
    let(:fault_message) do
      "A business validation error has occurred while processing your request: " \
        "Business Validation Error: Invoice currency EUR is not the currency of customer 58."
    end

    before do
      allow(lago_client).to receive(:post_with_response).and_raise(LagoHttpClient::HttpError.new(424, fault, nil))
    end

    it "fails without a retry and sends the error webhook" do
      result = service_call

      expect(result.error).to be_a(BaseService::NonRetryableFailure)
      expect(result.error.code).to eq("Validation error")
      expect(result.error.error_message).to eq(fault_message)
      expect_error_webhook("Validation error", fault_message)
    end
  end

  context "when Nango refuses the call" do
    let(:body) { {error: {code: "not_found", message: "Action not found"}}.to_json }

    before do
      allow(lago_client).to receive(:post_with_response).and_raise(LagoHttpClient::HttpError.new(404, body, nil))
    end

    it "fails without a retry and sends the Nango error" do
      result = service_call

      expect(result.error).to be_a(BaseService::NonRetryableFailure)
      expect(result.error.code).to eq("not_found")
      expect(result.error.error_message).to eq("Action not found")
      expect_error_webhook("not_found", "Action not found")
    end
  end

  context "when QuickBooks answers with a system fault" do
    let(:system_fault) do
      {error: {code: "script_http_error", payload: {Fault: {Error: [{Message: "An application error has occurred", code: "10000"}], type: "SystemFault"}}}}.to_json
    end

    before do
      allow(lago_client).to receive(:post_with_response).and_raise(LagoHttpClient::HttpError.new(424, system_fault, nil))
    end

    it "raises so the job retries" do
      expect { service_call }.to raise_error(LagoHttpClient::HttpError)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when Nango answers a server error" do
    before do
      allow(lago_client).to receive(:post_with_response).and_raise(LagoHttpClient::HttpError.new(503, "{}", nil))
    end

    it "raises so the job retries" do
      expect { service_call }.to raise_error(LagoHttpClient::HttpError)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when QuickBooks answers 429" do
    before do
      allow(lago_client).to receive(:post_with_response)
        .and_raise(LagoHttpClient::HttpError.new(429, {error: {message: "Too Many Requests"}}.to_json, nil))
    end

    it "waits for the next window without a webhook" do
      expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when the QuickBooks limiter is full" do
    let(:limiter) { instance_double(Throttling::Base, check: false) }

    it "waits for the next window without calling Nango" do
      expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
      expect(lago_client).not_to have_received(:post_with_response)
    end
  end

  def expect_error_webhook(code, message)
    expect(SendWebhookJob).to have_been_enqueued.with(
      "customer.accounting_provider_error",
      customer,
      provider: "quickbooks",
      provider_code: integration.code,
      provider_error: {message:, error_code: code}
    ).exactly(:once)
  end
end
