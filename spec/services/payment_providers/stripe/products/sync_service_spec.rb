# frozen_string_literal: true

require "rails_helper"

# The Stripe answers are captured from a test-mode account on 2026-12-30, with the ids replaced.
RSpec.describe PaymentProviders::Stripe::Products::SyncService do
  subject(:result) { described_class.call(integration:) }

  let_it_be(:organization) { create_default(:organization) }

  let(:stripe_provider) do
    create(:stripe_provider, organization:, code: "stripe_eu", secret_key: "sk_test_connection_key", invoice_in_stripe: true)
  end
  let(:integration) { create(:stripe_invoicing_integration, organization:, stripe_provider:) }
  let(:products_url) { "https://api.stripe.com/v1/products" }
  let(:picker_query) { {active: "true", limit: "100"} }
  let(:stored_product_ids) { integration.integration_items.where(item_type: :standard).pluck(:external_id) }

  def fixture(file)
    get_stripe_fixtures(file, version: "2025-04-30.basil")
  end

  describe ".call" do
    let(:old_product) { create(:integration_item, integration:, external_id: "prod_old", external_name: "Old product") }
    let(:account_item) { create(:integration_item, integration:, item_type: :account, external_id: "prod_001") }
    let(:other_connection_item) do
      other_integration = create(:stripe_invoicing_integration, organization:, stripe_provider: create(:stripe_provider, organization:))
      create(:integration_item, integration: other_integration, external_id: "prod_001")
    end
    let(:netsuite_item) { create(:integration_item, integration: create(:netsuite_integration, organization:), external_id: "prod_001") }
    let(:kept_items) { [old_product, account_item, other_connection_item, netsuite_item] }

    before do
      kept_items
      allow(Rails.logger).to receive(:warn)
      stub_request(:get, products_url).with(query: {limit: "100"})
        .to_return(status: 200, body: fixture("product_list_with_archived_response.json"))
      stub_request(:get, products_url).with(query: picker_query)
        .to_return(status: 200, body: fixture("product_list_response.json"))
    end

    it "replaces the stored products with the active products of the account" do
      expect(result).to be_success

      expect(result.items.map { |item| [item.external_id, item.external_name] }).to eq(
        [
          ["prod_005", "Capture telephony top-up"],
          ["prod_003", "Capture platform fee"],
          ["prod_002", "Capture AI credits"],
          ["prod_001", "Capture telephony usage"]
        ]
      )
      # Tax stays in Stripe: the tax code of a product is not copied.
      expect(result.items.map(&:external_account_code)).to eq([nil, nil, nil, nil])
      expect(integration.integration_items.where(item_type: :standard)).to match_array(result.items)
      expect(result.items.map(&:organization_id).uniq).to eq([organization.id])
      expect(IntegrationItem.where.not(integration_id: integration.id).or(IntegrationItem.where.not(item_type: :standard)))
        .to match_array([account_item, other_connection_item, netsuite_item])
    end

    it "asks Stripe for active products only, with the key of the connection" do
      result

      expect(a_request(:get, products_url).with(query: picker_query, headers: {"Authorization" => "Bearer sk_test_connection_key"}))
        .to have_been_made.once
      expect(a_request(:get, products_url).with(query: {limit: "100"})).not_to have_been_made
      expect(stored_product_ids).not_to include("prod_004")
    end

    context "when the account has no active product" do
      before do
        stub_request(:get, products_url).with(query: picker_query)
          .to_return(status: 200, body: fixture("product_list_empty_response.json"))
      end

      it "succeeds and removes the stored products" do
        expect(result).to be_success

        expect(result.items).to be_empty
        expect(IntegrationItem.all).to match_array([account_item, other_connection_item, netsuite_item])
      end
    end

    context "with the client that sends the request" do
      let(:client_configs) { [] }

      before do
        stub_request(:get, products_url).with(query: picker_query).to_return do
          client_configs << ::Stripe::StripeClient.active_client.config
          {status: 200, body: fixture("product_list_response.json")}
        end
      end

      it "uses short timeouts and no retry, as it runs inside a request" do
        expect(result).to be_success

        expect(client_configs.sole).to have_attributes(open_timeout: 5, read_timeout: 5, write_timeout: 5, max_network_retries: 0)
      end
    end

    context "when the products do not fit in one page" do
      before do
        stub_const("#{described_class}::PAGE_SIZE", 2)
        stub_const("#{described_class}::MAX_REQUESTS", max_requests)
        stub_request(:get, products_url).with(query: {active: "true", limit: "2"})
          .to_return(status: 200, body: fixture("product_list_first_page_response.json"))
        stub_request(:get, products_url).with(query: {active: "true", limit: "2", starting_after: "prod_003"})
          .to_return(status: 200, body: fixture("product_list_second_page_response.json"))
      end

      context "when they fit in the allowed requests" do
        let(:max_requests) { 2 }

        it "reads every page after the last product of the previous one" do
          expect(result).to be_success

          expect(result.items.map(&:external_id)).to eq(%w[prod_005 prod_003 prod_002 prod_001])
          expect(stored_product_ids).to match_array(%w[prod_005 prod_003 prod_002 prod_001])
          expect(a_request(:get, products_url).with(query: {active: "true", limit: "2", starting_after: "prod_003"}))
            .to have_been_made.once
        end
      end

      context "when they need more than the allowed requests" do
        let(:max_requests) { 1 }

        it "fails with the maximum and keeps the stored products" do
          expect(result).not_to be_success

          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(products: ["too_many_products"])
          expect(result.error.meta).to eq(products: {max_items: 2}) # 1 request of 2 products
          expect(IntegrationItem.all).to match_array(kept_items)
          expect(Rails.logger).to have_received(:warn).with(
            %(Stripe products over the fetch limit {"organization_id":"#{organization.id}","provider_code":"stripe_eu","fetched":2})
          )
        end
      end
    end

    context "when Stripe does not know the key" do
      before do
        stub_request(:get, products_url).with(query: picker_query)
          .to_return(status: 401, body: fixture("product_list_invalid_key_response.json"))
      end

      it "fails with the refused key error, keeps the stored products and logs no Stripe message" do
        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(
          third_party: "Stripe",
          error_code: "stripe_key_cannot_read_products",
          error_message: "The Stripe key of this connection cannot read products"
        )
        expect(IntegrationItem.all).to match_array(kept_items)
        expect(Rails.logger).to have_received(:warn).with(
          %(Stripe products read failed {"organization_id":"#{organization.id}","provider_code":"stripe_eu",) +
            %("error":"Stripe::AuthenticationError","status":401})
        ).once
      end
    end

    context "when the key has no read access to products" do
      # No restricted key was available to capture this answer, so the error the gem raises for a 403 is raised directly.
      before do
        allow(::Stripe::Product).to receive(:list).and_raise(::Stripe::PermissionError.new("Restricted key", http_status: 403))
      end

      it "fails with the refused key error and keeps the stored products" do
        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error.error_code).to eq("stripe_key_cannot_read_products")
        expect(IntegrationItem.all).to match_array(kept_items)
        expect(Rails.logger).to have_received(:warn).with(
          %(Stripe products read failed {"organization_id":"#{organization.id}","provider_code":"stripe_eu",) +
            %("error":"Stripe::PermissionError","status":403})
        ).once
      end
    end

    context "when Stripe cannot be reached" do
      before { stub_request(:get, products_url).with(query: picker_query).to_timeout }

      it "fails with the unavailable error and keeps the stored products" do
        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(
          third_party: "Stripe",
          error_code: "stripe_unavailable",
          error_message: "Stripe did not return the products"
        )
        expect(IntegrationItem.all).to match_array(kept_items)
        expect(a_request(:get, products_url).with(query: picker_query)).to have_been_made.once
        expect(Rails.logger).to have_received(:warn).with(
          %(Stripe products read failed {"organization_id":"#{organization.id}","provider_code":"stripe_eu",) +
            %("error":"Stripe::APIConnectionError"})
        ).once
      end
    end

    context "when a later page fails" do
      before do
        stub_const("#{described_class}::PAGE_SIZE", 2)
        stub_request(:get, products_url).with(query: {active: "true", limit: "2"})
          .to_return(status: 200, body: fixture("product_list_first_page_response.json"))
        stub_request(:get, products_url).with(query: {active: "true", limit: "2", starting_after: "prod_003"})
          .to_return(status: 502, body: "<html>Bad Gateway</html>")
      end

      it "fails with the unavailable error and keeps the stored products" do
        expect(result).not_to be_success

        expect(result.error.error_code).to eq("stripe_unavailable")
        expect(IntegrationItem.all).to match_array(kept_items)
        expect(Rails.logger).to have_received(:warn).with(
          %(Stripe products read failed {"organization_id":"#{organization.id}","provider_code":"stripe_eu",) +
            %("error":"Stripe::APIError","status":502})
        ).once
      end
    end

    context "when the Stripe connection of the integration is deleted" do
      let(:stripe_provider) { create(:stripe_provider, organization:, deleted_at: Time.current) }

      it "fails with a not found error without calling Stripe" do
        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("stripe_provider")
        expect(a_request(:get, products_url)).not_to have_been_made
        expect(IntegrationItem.all).to match_array(kept_items)
      end
    end
  end
end
