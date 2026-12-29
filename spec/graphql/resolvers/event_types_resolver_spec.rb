# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::EventTypesResolver do
  let(:wallet_events) do
    %w[
      plan_wallet.created plan_wallet.updated plan_wallet.deleted
      contract_wallet.created contract_wallet.updated
      contract_wallet_transaction.created contract_wallet_transaction.updated contract_wallet_transaction.payment_failure
    ]
  end

  let(:expected_product_catalog_event_types) do
    %w[
      product_category.created product_category.updated product_category.deleted
      product.created product.updated product.deleted
      product_filter.created product_filter.updated product_filter.deleted
      rate_card.created rate_card.updated rate_card.deleted
      rate_card_rate.created rate_card_rate.updated rate_card_rate.deleted
      plan_rate_card.created plan_rate_card.updated plan_rate_card.deleted
      plan_entitlement.created plan_entitlement.updated plan_entitlement.deleted
      contract_rate_card.created contract_rate_card.updated contract_rate_card.deleted
      contract_entitlement.created contract_entitlement.updated contract_entitlement.deleted
      contract.created contract.updated contract.published contract.started contract.terminated contract.canceled
    ] + wallet_events
  end

  let(:required_permission) { "developers:manage" }
  let(:user) { create(:user, organizations: [organization]) }
  let(:organization) { create(:organization) }
  let(:query) do
    <<~GQL
      query {
        eventTypes { name description category deprecated key }
      }
    GQL
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "developers:manage"

  it "marks exactly the approved product catalog event types" do
    expect(product_catalog_event_types).to match_array(expected_product_catalog_event_types)
  end

  it "returns shared event types without product catalog options when the feature is disabled" do
    result = execute_graphql(
      current_user: user,
      current_organization: organization,
      permissions: required_permission,
      query:
    )

    event_types_response = result["data"]["eventTypes"]
    expect(event_types_response.map { |event_type| event_type["name"] }).to match_array(
      WebhookEndpoint::WEBHOOK_EVENT_TYPES - product_catalog_event_types
    )
    expect(event_types_response.map { |event_type| event_type["name"] }).to include("plan.created", "plan.updated", "plan.deleted")
    expect(event_types_response.map { |event_type| event_type["name"] } & product_catalog_event_types).to be_empty
  end

  context "when only product catalog is enabled" do
    let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }

    it "hides plan wallet, contract wallet and transaction events" do
      result = execute_graphql(current_user: user, current_organization: organization, permissions: required_permission, query:)

      expect(result["data"]["eventTypes"].pluck("name")).to match_array(
        WebhookEndpoint::WEBHOOK_EVENT_TYPES - wallet_events
      )
    end
  end

  context "when product catalog and catalog wallets are enabled" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }

    it "includes product catalog event types without requiring a premium license" do
      result = execute_graphql(
        current_user: user,
        current_organization: organization,
        permissions: required_permission,
        query:
      )

      event_types_response = result["data"]["eventTypes"].map { |event_type| event_type["name"] }
      expect(event_types_response).to match_array(WebhookEndpoint::WEBHOOK_EVENT_TYPES)
      expect(event_types_response & product_catalog_event_types).to match_array(product_catalog_event_types)
    end

    it "groups plan, contract and wallet events by resource" do
      result = execute_graphql(
        current_user: user,
        current_organization: organization,
        permissions: required_permission,
        query:
      )

      categories_by_name = result["data"]["eventTypes"].to_h { |event_type| event_type.values_at("name", "category") }

      plan_events = %w[
        plan_rate_card.created plan_rate_card.updated plan_rate_card.deleted
        plan_entitlement.created plan_entitlement.updated plan_entitlement.deleted
      ]
      contract_events = %w[
        contract.created contract.updated contract.published contract.started contract.terminated contract.canceled
        contract_rate_card.created contract_rate_card.updated contract_rate_card.deleted
        contract_entitlement.created contract_entitlement.updated contract_entitlement.deleted
      ]

      expect(categories_by_name.slice(*plan_events)).to eq(plan_events.index_with("PLANS"))
      expect(categories_by_name.slice(*contract_events)).to eq(contract_events.index_with("CONTRACTS"))
      expect(categories_by_name.slice(*wallet_events)).to eq(wallet_events.index_with("WALLETS_AND_CREDITS"))
    end
  end

  context "when an event type is behind a rollout flag" do
    before do
      stub_const(
        "WebhookEndpoint::WEBHOOK_EVENT_TYPE_CONFIG",
        WebhookEndpoint::WEBHOOK_EVENT_TYPE_CONFIG.merge(
          customer_created: WebhookEndpoint::WEBHOOK_EVENT_TYPE_CONFIG[:customer_created].merge(feature_flag: "order_forms")
        )
      )
    end

    it "hides the event type from an organization without the flag" do
      result = execute_graphql(current_user: user, current_organization: organization, permissions: required_permission, query:)

      expect(result["data"]["eventTypes"].map { |event_type| event_type["name"] }).not_to include("customer.created")
    end

    context "when the organization has the flag" do
      let(:organization) { create(:organization, feature_flags: ["order_forms"]) }

      it "lists the event type" do
        result = execute_graphql(current_user: user, current_organization: organization, permissions: required_permission, query:)

        expect(result["data"]["eventTypes"].map { |event_type| event_type["name"] }).to include("customer.created")
      end
    end
  end

  def product_catalog_event_types
    WebhookEndpoint::WEBHOOK_EVENT_TYPE_CONFIG.values.filter_map do |event_type|
      event_type[:name] if event_type[:product_catalog_only]
    end
  end
end
