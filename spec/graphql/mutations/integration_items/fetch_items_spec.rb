# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::IntegrationItems::FetchItems do
  let(:required_permission) { "organization:integrations:update" }
  let(:organization) { membership.organization }
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:integration_item) { create(:integration_item, integration:) }
  let(:sync_service) { instance_double(Integrations::Aggregator::SyncService) }
  let(:items_response) do
    File.read(Rails.root.join("spec/fixtures/integration_aggregator/items_response.json"))
  end
  let(:mutation) do
    <<~GQL
      mutation($input: FetchIntegrationItemsInput!) {
        fetchIntegrationItems(input: $input) {
          collection { externalName, externalAccountCode, externalId }
        }
      }
    GQL
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let_it_be(:membership) { create_default(:membership) }

  before do
    allow(Integrations::Aggregator::SyncService).to receive(:call).and_return(true)

    stub_request(:get, "https://api.nango.dev/records?model=Item&limit=450")
      .to_return(status: 200, body: items_response, headers: {})

    integration_item
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  it "fetches the integration items" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {integrationId: integration.id}
      }
    )

    result_data = result["data"]["fetchIntegrationItems"]

    external_ids = result_data["collection"].map { |value| value["externalId"] }

    expect(external_ids).to eq(%w[755 745 753 484 828])
    expect(integration.integration_items.where(item_type: :standard).count).to eq(5)
  end

  it "syncs an accounting integration through Nango, without any request to Stripe" do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {integrationId: integration.id}
      }
    )

    expect(Integrations::Aggregator::SyncService).to have_received(:call).with(integration:, options: {only_items: true}).once
    expect(a_request(:get, "https://api.nango.dev/records?model=Item&limit=450")).to have_been_made.once
    expect(a_request(:any, /api\.stripe\.com/)).not_to have_been_made
  end

  context "with a Stripe invoicing integration" do
    subject(:result) do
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

    let(:stripe_provider) do
      create(:stripe_provider, organization:, secret_key: "sk_test_connection_key", invoice_in_stripe:)
    end
    let(:invoice_in_stripe) { true }
    let(:integration) { create(:stripe_invoicing_integration, organization:, stripe_provider:) }
    let(:integration_item) { create(:integration_item, integration:, external_id: "prod_old") }
    let(:products_response) do
      {status: 200, body: get_stripe_fixtures("product_list_response.json", version: "2025-04-30.basil")}
    end
    let(:products_query) { {active: "true", limit: "100"} }
    let(:products_request) do
      stub_request(:get, "https://api.stripe.com/v1/products")
        .with(query: products_query, headers: {"Authorization" => "Bearer sk_test_connection_key"})
        .to_return(products_response)
    end

    before { products_request }

    it "returns the active products of the Stripe account, without any request to Nango" do
      expect(result["data"]["fetchIntegrationItems"]["collection"]).to eq(
        [
          {"externalId" => "prod_005", "externalName" => "Capture telephony top-up", "externalAccountCode" => "txcd_10000000"},
          {"externalId" => "prod_003", "externalName" => "Capture platform fee", "externalAccountCode" => nil},
          {"externalId" => "prod_002", "externalName" => "Capture AI credits", "externalAccountCode" => "txcd_10103001"},
          {"externalId" => "prod_001", "externalName" => "Capture telephony usage", "externalAccountCode" => "txcd_10000000"}
        ]
      )
      expect(integration.integration_items.where(item_type: :standard).pluck(:external_id))
        .to match_array(%w[prod_005 prod_003 prod_002 prod_001])
      expect(products_request).to have_been_requested.once
      expect(Integrations::Aggregator::SyncService).not_to have_received(:call)
      expect(a_request(:any, /api\.nango\.dev/)).not_to have_been_made
    end

    context "when the option is turned off and the integration is kept" do
      let(:invoice_in_stripe) { false }

      it "still reads the products, so that they are ready when the option is turned on again" do
        expect(result["data"]["fetchIntegrationItems"]["collection"].map { it["externalId"] })
          .to eq(%w[prod_005 prod_003 prod_002 prod_001])
        expect(integration.integration_items.where(item_type: :standard).pluck(:external_id))
          .to match_array(%w[prod_005 prod_003 prod_002 prod_001])
        expect(products_request).to have_been_requested.once
      end
    end

    context "when the integration belongs to another organization" do
      let(:other_organization) { create(:organization) }
      let(:stripe_provider) { create(:stripe_provider, organization: other_organization, secret_key: "sk_test_connection_key") }
      let(:integration) { create(:stripe_invoicing_integration, organization: other_organization, stripe_provider:) }

      # An integration that is not found fails on the Nango path, as it does for every integration.
      it "makes no request to Stripe and keeps the products of that organization" do
        expect { result }.to raise_error(NoMethodError)

        expect(products_request).not_to have_been_requested
        expect(integration.integration_items.reload).to eq([integration_item])
      end
    end

    context "when Stripe does not know the key" do
      let(:products_response) do
        {status: 401, body: get_stripe_fixtures("product_list_invalid_key_response.json", version: "2025-04-30.basil")}
      end

      it "returns the refused key error and keeps the stored products" do
        expect(result["data"]).to be_nil
        expect(result["errors"].sole).to include(
          "message" => "Unprocessable Entity",
          "extensions" => {
            "status" => 422,
            "code" => "third_party_error",
            "details" => {"error" => "Stripe: stripe_key_cannot_read_products - The Stripe key of this connection cannot read products"}
          }
        )
        expect(integration.integration_items.reload).to eq([integration_item])
      end
    end

    context "when the account has more products than the reload reads" do
      let(:products_query) { {active: "true", limit: "2"} }
      let(:products_response) do
        {status: 200, body: get_stripe_fixtures("product_list_first_page_response.json", version: "2025-04-30.basil")}
      end

      before do
        stub_const("PaymentProviders::Stripe::Products::SyncService::PAGE_SIZE", 2)
        stub_const("PaymentProviders::Stripe::Products::SyncService::MAX_REQUESTS", 1)
      end

      it "returns the too many products error and keeps the stored products" do
        expect(result["data"]).to be_nil
        expect(result["errors"].sole).to include(
          "message" => "Unprocessable Entity",
          "extensions" => {"status" => 422, "code" => "unprocessable_entity", "details" => {"products" => ["too_many_products"]}}
        )
        expect(integration.integration_items.reload).to eq([integration_item])
      end
    end
  end

  context "with a quickbooks integration" do
    let(:integration) { create(:quickbooks_integration, organization:) }
    let(:active_item) do
      JSON.parse(File.read(Rails.root.join("spec/fixtures/integration_aggregator/quickbooks_items_response.json")))["records"].first
    end
    let(:inactive_item) { active_item.merge("id" => "2", "name" => "Inactive", "active" => false) }
    let(:deleted_item) do
      active_item.merge(
        "id" => "3",
        "name" => "Deleted",
        "_nango_metadata" => active_item["_nango_metadata"].merge("deleted_at" => "2026-01-02T00:00:00.000000+00:00")
      )
    end
    let(:items_response) { {records: [active_item, inactive_item, deleted_item], next_cursor: nil}.to_json }
    let(:sync_request) do
      stub_request(:post, "https://api.nango.dev/sync/trigger")
        .with(body: hash_including(provider_config_key: "quickbooks", syncs: ["items"]))
        .to_return(status: 200, body: "{}")
    end

    before do
      allow(Integrations::Aggregator::SyncService).to receive(:call).and_call_original
      sync_request
    end

    it "stores the active quickbooks items from the items sync and skips inactive or deleted ones" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {integrationId: integration.id}
        }
      )

      collection = result["data"]["fetchIntegrationItems"]["collection"]

      expect(sync_request).to have_been_requested.once
      expect(collection.map { |value| value.slice("externalId", "externalName") })
        .to eq([{"externalId" => "1", "externalName" => "Consulting"}])
      expect(integration.integration_items.where(item_type: :standard).pluck(:external_id, :external_name))
        .to eq([["1", "Consulting"]])
    end

    context "when the integration is flagged with a realm id mismatch" do
      let(:integration) do
        create(:quickbooks_integration, organization:, settings: {realm_id: "1234567890", sandbox: false, realm_id_mismatch: true})
      end

      it "returns realm_id_changed without any request to Nango and keeps the stored items" do
        result = execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query: mutation,
          variables: {
            input: {integrationId: integration.id}
          }
        )

        expect(result["data"]).to be_nil
        expect(result["errors"].sole).to include(
          "message" => "forbidden",
          "extensions" => {"status" => 403, "code" => "realm_id_changed"}
        )
        expect(sync_request).not_to have_been_requested
        expect(a_request(:get, %r{api.nango.dev/records})).not_to have_been_made
        expect(integration.integration_items.reload).to eq([integration_item])
      end
    end
  end
end
