# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::IntegrationItems::FetchTaxCodes do
  let(:required_permission) { "organization:integrations:update" }
  let(:organization) { membership.organization }
  let(:integration) { create(:quickbooks_integration, organization:) }
  let(:mutation) do
    <<~GQL
      mutation($input: FetchIntegrationTaxCodesInput!) {
        fetchIntegrationTaxCodes(input: $input) {
          collection { id, externalId, externalName, itemType, taxRate }
        }
      }
    GQL
  end
  let(:tax_codes_response) do
    File.read(Rails.root.join("spec/fixtures/integration_aggregator/quickbooks_tax_codes_response.json"))
  end
  let(:tax_rates_response) do
    File.read(Rails.root.join("spec/fixtures/integration_aggregator/quickbooks_tax_rates_response.json"))
  end
  let(:tax_codes_request) do
    stub_request(:post, "https://api.nango.dev/action/trigger")
      .with(
        body: {
          action_name: "query-entities",
          input: {query: "SELECT * FROM TaxCode STARTPOSITION 1 MAXRESULTS 1000"}
        }
      )
      .to_return(status: 200, body: tax_codes_response, headers: {"Content-Type" => "application/json"})
  end
  let(:tax_rates_request) do
    stub_request(:post, "https://api.nango.dev/action/trigger")
      .with(
        body: {
          action_name: "query-entities",
          input: {query: "SELECT * FROM TaxRate STARTPOSITION 1 MAXRESULTS 1000"}
        }
      )
      .to_return(status: 200, body: tax_rates_response, headers: {"Content-Type" => "application/json"})
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let_it_be(:membership) { create_default(:membership) }

  before do
    tax_codes_request
    tax_rates_request
  end

  def fetch_tax_codes
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {integrationId: integration.id}
      }
    )
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "stores the active quickbooks tax codes with their total rate without triggering a sync" do
    result = fetch_tax_codes

    collection = result["data"]["fetchIntegrationTaxCodes"]["collection"]

    expect(tax_codes_request).to have_been_requested.once
    expect(tax_rates_request).to have_been_requested.once
    expect(WebMock).not_to have_requested(:post, "https://api.nango.dev/sync/trigger")
    expect(collection.map { |item| item.except("id") }).to eq(
      [
        {"externalId" => "10", "externalName" => "Lago Tax", "itemType" => "tax", "taxRate" => 0.0},
        {"externalId" => "11", "externalName" => "Zero Rated", "itemType" => "tax", "taxRate" => 0.0},
        {"externalId" => "12", "externalName" => "NY City", "itemType" => "tax", "taxRate" => 8.375},
        {"externalId" => "13", "externalName" => "TAX", "itemType" => "tax", "taxRate" => nil},
        {"externalId" => "14", "externalName" => "Broken Rate", "itemType" => "tax", "taxRate" => nil}
      ]
    )
    expect(collection.map { |item| item["id"] })
      .to match_array(integration.integration_items.where(item_type: :tax).pluck(:id))
    expect(integration.integration_items.where(external_id: "15")).not_to exist
  end

  it "replaces only the tax codes of the integration" do
    standard_item = create(:integration_item, integration:, item_type: :standard)
    account_item = create(:integration_item, integration:, item_type: :account)
    customer_item = create(:integration_item, integration:, item_type: :customer)
    stale_tax_code = create(:integration_item, integration:, item_type: :tax, external_id: "1", external_name: "Stale")
    other_integration = create(:quickbooks_integration, organization: create(:organization))
    other_tax_code = create(:integration_item, integration: other_integration, item_type: :tax)

    fetch_tax_codes

    expect(IntegrationItem.where(id: stale_tax_code.id)).not_to exist
    expect(integration.integration_items.where(item_type: :tax).pluck(:external_id)).to match_array(%w[10 11 12 13 14])
    expect(integration.integration_items.where(id: [standard_item.id, account_item.id, customer_item.id]).count).to eq(3)
    expect(other_tax_code.reload).to be_persisted
  end

  context "when the tax codes service fails" do
    before do
      allow(Integrations::Aggregator::TaxCodesService).to receive(:call).with(integration:).and_return(
        Integrations::Aggregator::TaxCodesService::Result.new.tap do |result|
          result.service_failure!(code: "action_script_runtime_error", message: "boom")
        end
      )
    end

    it "returns the service error" do
      result = fetch_tax_codes

      expect(result["data"]).to be_nil
      expect_graphql_error(result:, message: "action_script_runtime_error")
    end
  end

  context "when the tax codes service is throttled" do
    before do
      allow(Integrations::Aggregator::TaxCodesService).to receive(:call).with(integration:)
        .and_raise(BaseService::NextWindowThrottlingError.new(provider_name: :quickbooks))
    end

    it "returns a too many requests error" do
      result = fetch_tax_codes

      expect(result["data"]).to be_nil
      expect_graphql_error(result:, message: "too_many_provider_requests")
      expect(result["errors"].first["extensions"]).to include("status" => 429, "code" => "too_many_provider_requests")
    end
  end

  context "with a Xero integration" do
    let(:integration) { create(:xero_integration, organization:) }

    it "returns not found and calls nothing" do
      result = fetch_tax_codes

      expect_graphql_error(result:, message: "Resource not found")
      expect(WebMock).not_to have_requested(:any, /nango/)
    end
  end

  context "with an integration of another organization" do
    let(:integration) { create(:quickbooks_integration, organization: create(:organization)) }

    it "returns not found and calls nothing" do
      result = fetch_tax_codes

      expect_graphql_error(result:, message: "Resource not found")
      expect(WebMock).not_to have_requested(:any, /nango/)
    end
  end

  context "when QuickBooks has more tax codes than the fetch limit" do
    let(:tax_codes_request) do
      full_page = {records: Array.new(1000) { |index| {Id: (100 + index).to_s, Name: "Code", Active: true} }}
      stub_request(:post, "https://api.nango.dev/action/trigger")
        .to_return(status: 200, body: full_page.to_json, headers: {"Content-Type" => "application/json"})
    end

    it "returns a validation error and keeps the stored tax codes" do
      stored_tax_code = create(:integration_item, integration:, item_type: :tax, external_id: "1")

      result = fetch_tax_codes

      expect_graphql_error(result:, message: "unprocessable_entity", details: {taxCodes: ["too_many_tax_codes"]})
      expect(integration.integration_items.tax.pluck(:id)).to eq([stored_tax_code.id])
    end
  end
end
