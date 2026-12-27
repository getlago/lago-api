# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Xero::Invoices::CreateService do
  subject(:result) { described_class.call(record: invoice, link: integration_customer) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:integration) { create(:xero_integration, organization:, sync_invoices: true) }
  let_it_be(:integration_customer) { create(:xero_customer, integration:, customer:) }
  let_it_be(:invoice) { create(:invoice, customer:, organization:, status: :finalized) }

  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:response) { instance_double(Net::HTTPOK, body:) }
  let(:body) { "xero-invoice-1".to_json }
  let(:requests) { [] }
  let(:headers) do
    {
      "Connection-Id" => integration.connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => "xero"
    }
  end
  let(:payload) do
    Integrations::Aggregator::Invoices::Payloads::Xero.new(integration_customer:, invoice:).body
  end

  before do
    allow(LagoHttpClient::Client).to receive(:new)
      .with("https://api.nango.dev/action/trigger", retries_on: [OpenSSL::SSL::SSLError])
      .and_return(lago_client)
    allow(lago_client).to receive(:post_with_response) do |*args|
      requests << args
      response
    end
  end

  it "creates the invoice in Xero and stores its id" do
    expect { result }.to change(IntegrationResource, :count).by(1)

    expect(result).to be_success
    expect(result.external_id).to eq("xero-invoice-1")
    expect(requests).to eq([[{action_name: "xero-create-invoice", input: payload}, headers]])
    expect(IntegrationResource.last).to have_attributes(
      organization_id: organization.id,
      integration_id: integration.id,
      syncable: invoice,
      resource_type: "invoice",
      external_id: "xero-invoice-1"
    )
  end

  it "sends the same request as the service of the previous structure" do
    Integrations::Aggregator::Invoices::CreateService.call(invoice:)
    IntegrationResource.where(syncable: invoice).delete_all
    described_class.call(record: invoice, link: integration_customer)

    expect(requests.size).to eq(2)
    expect(requests.last).to eq(requests.first)
  end

  context "when the invoice is already in Xero" do
    before do
      create(:integration_resource, integration:, organization:, syncable: invoice, resource_type: :invoice, external_id: "xero-invoice-0")
    end

    it "does not call Xero again" do
      expect { result }.not_to change(IntegrationResource, :count)

      expect(result.external_id).to eq("xero-invoice-0")
      expect(requests).to eq([])
    end
  end

  context "when Xero answers with the invoices it accepted" do
    let(:body) { {succeededInvoices: [{id: "xero-invoice-2"}], failedInvoices: []}.to_json }

    it "stores the id of the accepted invoice" do
      expect(result.external_id).to eq("xero-invoice-2")
    end
  end

  context "when Xero refuses the invoice" do
    let(:body) do
      {
        succeededInvoices: [],
        failedInvoices: [{validation_errors: [{Message: "Account code is missing"}, {Message: "Tax type is invalid"}]}]
      }.to_json
    end

    it "fails without a retry and sends the error webhook" do
      expect { result }.to have_enqueued_job(SendWebhookJob).with(
        "customer.accounting_provider_error",
        customer,
        provider: "xero",
        provider_code: integration.code,
        provider_error: {message: "Account code is missing. Tax type is invalid", error_code: "Validation error"}
      )

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NonRetryableFailure)
      expect(IntegrationResource.where(syncable: invoice)).to be_empty
    end
  end

  context "when Nango answers with an error" do
    let(:http_error) { LagoHttpClient::HttpError.new(error_code, error_body, nil) }
    let(:error_code) { 400 }
    let(:error_body) { {error: {payload: {name: "invalid_contact", message: "The contact does not exist"}}}.to_json }

    before { allow(lago_client).to receive(:post_with_response).and_raise(http_error) }

    it "fails without a retry and sends the error webhook" do
      expect { result }.to have_enqueued_job(SendWebhookJob).with(
        "customer.accounting_provider_error",
        customer,
        provider: "xero",
        provider_code: integration.code,
        provider_error: {message: "The contact does not exist", error_code: "invalid_contact"}
      )

      expect(result.error).to be_a(BaseService::NonRetryableFailure)
    end

    context "with a server error" do
      let(:error_code) { 502 }

      it "sends the error webhook and raises an error the job retries" do
        expect { result }.to have_enqueued_job(SendWebhookJob)
          .and raise_error(Lago::Integrations::Errors::Transient, "The contact does not exist")
      end

      it "keeps the response body out of the error" do
        expect { result }.to raise_error { |error| expect(error.cause).to be_nil }
      end
    end

    context "with the Nango request limit" do
      let(:error_code) { 500 }
      let(:error_body) { {error: {code: "SSS_REQUEST_LIMIT_EXCEEDED"}}.to_json }

      it "raises a throttled error and sends no webhook" do
        expect { expect { result }.to raise_error(Lago::Integrations::Errors::Throttled) }
          .not_to have_enqueued_job(SendWebhookJob)
      end
    end
  end

  context "when the Xero rate limit of Lago is reached" do
    let(:limiter) { instance_double(Throttling::Base, check: false) }

    before { allow(Throttling).to receive(:for).with(:xero).and_return(limiter) }

    it "raises a throttling error before calling Xero" do
      expect { result }.to raise_error(BaseService::ThrottlingError)

      expect(requests).to eq([])
    end
  end
end
