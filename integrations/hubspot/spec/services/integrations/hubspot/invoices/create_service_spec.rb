# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Hubspot::Invoices::CreateService do
  subject(:result) { described_class.call(record: invoice, link: integration_customer) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:integration) { create(:hubspot_integration, organization:, sync_invoices: true, invoices_properties_version: 2) }
  let_it_be(:integration_customer) { create(:hubspot_customer, integration:, customer:) }

  let(:invoice) { create(:invoice, customer:, organization:, status: :finalized) }
  let(:file_url) { "https://lago.example/invoice.pdf" }
  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:response) { instance_double(Net::HTTPOK, body:) }
  let(:body) { {id: "hubspot-record-1"}.to_json }
  let(:requests) { [] }
  let(:headers) do
    {
      "Connection-Id" => integration.connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => "hubspot"
    }
  end
  let(:payload) do
    Integrations::Aggregator::Invoices::Payloads::Hubspot.new(integration_customer:, invoice:).create_body
  end

  before do
    allow(invoice).to receive(:file_url).and_return(file_url)
    allow(Integrations::Hubspot::Invoices::DeployPropertiesService).to receive(:call)
    allow(LagoHttpClient::Client).to receive(:new)
      .with("https://api.nango.dev/action/trigger", retries_on: [OpenSSL::SSL::SSLError])
      .and_return(lago_client)
    allow(lago_client).to receive(:post_with_response) do |*args|
      requests << args
      response
    end
  end

  it "creates the record in Hubspot and stores its id" do
    expect { result }.to change(IntegrationResource, :count).by(1)

    expect(result.external_id).to eq("hubspot-record-1")
    expect(requests).to eq([[{action_name: "create-record", input: payload}, headers]])
    expect(Integrations::Hubspot::Invoices::DeployPropertiesService).to have_received(:call).with(integration:)
    expect(IntegrationResource.last).to have_attributes(
      organization_id: organization.id,
      integration_id: integration.id,
      syncable: invoice,
      resource_type: "invoice",
      external_id: "hubspot-record-1"
    )
  end

  it "enqueues the association of the record with the customer" do
    expect { result }
      .to have_enqueued_job(Integrations::Aggregator::Invoices::Hubspot::CreateCustomerAssociationJob).with(invoice:)
  end

  it "sends the same request as the service of the previous structure" do
    Integrations::Aggregator::Invoices::Hubspot::CreateService.call(invoice:)
    IntegrationResource.where(syncable: invoice).delete_all
    described_class.call(record: invoice, link: integration_customer)

    expect(requests.size).to eq(2)
    expect(requests.last).to eq(requests.first)
  end

  context "when the invoice is already in Hubspot" do
    before do
      create(:integration_resource, integration:, organization:, syncable: invoice, resource_type: :invoice, external_id: "hubspot-record-0")
    end

    it "does not call Hubspot again and still enqueues the association" do
      expect { result }
        .to have_enqueued_job(Integrations::Aggregator::Invoices::Hubspot::CreateCustomerAssociationJob)

      expect(result.external_id).to eq("hubspot-record-0")
      expect(requests).to eq([])
    end
  end

  context "when the PDF of the invoice is not generated yet" do
    let(:file_url) { nil }

    it "raises an error the job retries and calls nobody" do
      expect { result }.to raise_error(Lago::Integrations::Errors::NotReady, "invoice.file_url missing")

      expect(requests).to eq([])
    end
  end

  context "when Hubspot answers without an id" do
    let(:body) { {}.to_json }

    it "stores nothing and enqueues no association" do
      expect { result }
        .not_to have_enqueued_job(Integrations::Aggregator::Invoices::Hubspot::CreateCustomerAssociationJob)

      expect(result).to be_success
      expect(result.external_id).to be_nil
      expect(IntegrationResource.where(syncable: invoice)).to be_empty
    end
  end

  context "when Nango answers with an error" do
    let(:http_error) do
      LagoHttpClient::HttpError.new(400, {error: {payload: {name: "invalid_property", message: "Property is unknown"}}}.to_json, nil)
    end

    before { allow(lago_client).to receive(:post_with_response).and_raise(http_error) }

    it "fails without a retry and sends the CRM error webhook" do
      expect { result }.to have_enqueued_job(SendWebhookJob).with(
        "customer.crm_provider_error",
        customer,
        provider: "hubspot",
        provider_code: integration.code,
        provider_error: {message: "Property is unknown", error_code: "invalid_property"}
      )

      expect(result.error).to be_a(BaseService::NonRetryableFailure)
    end
  end
end
