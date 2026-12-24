# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractsResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables:
    )
  end

  let(:required_permission) { "contracts:view" }
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:customer) { create(:customer, organization:) }
  let(:variables) { {} }

  let(:query) do
    <<~GQL
      query($status: [ContractStatusEnum!], $externalCustomerId: String) {
        contracts(limit: 5, status: $status, externalCustomerId: $externalCustomerId) {
          collection { id externalId status }
          metadata { currentPage totalCount }
        }
      }
    GQL
  end

  let!(:active_contract) { create(:contract, organization:, customer:) }
  let!(:pending_contract) { create(:contract, :pending, organization:) }

  before { create(:contract) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the contracts of the organization" do
    response = execution["data"]["contracts"]

    expect(response["collection"].map { it["id"] }).to match_array([active_contract.id, pending_contract.id])
    expect(response["metadata"]["totalCount"]).to eq(2)
  end

  context "with a status filter" do
    let(:variables) { {status: ["pending"]} }

    it "returns only the matching contracts" do
      expect(execution["data"]["contracts"]["collection"].map { it["id"] }).to eq([pending_contract.id])
    end
  end

  context "with a draft contract" do
    let!(:draft_contract) { create(:contract, :draft, organization:) }
    let(:variables) { {status: ["draft"]} }

    it "returns it with its status" do
      expect(execution["data"]["contracts"]["collection"]).to eq([{"id" => draft_contract.id, "externalId" => draft_contract.external_id, "status" => "draft"}])
    end
  end

  context "with a customer filter" do
    let(:variables) { {externalCustomerId: customer.external_id} }

    it "returns only the customer's contracts" do
      expect(execution["data"]["contracts"]["collection"].map { it["id"] }).to eq([active_contract.id])
    end
  end

  context "with a billing entity filter" do
    let(:billing_entity) { create(:billing_entity, organization:) }
    let(:variables) { {billingEntityIds: [billing_entity.id]} }
    let!(:matching_contract) { create(:contract, organization:, billing_entity:) }

    let(:query) do
      <<~GQL
        query($billingEntityIds: [ID!]) {
          contracts(limit: 5, billingEntityIds: $billingEntityIds) {
            collection { id }
          }
        }
      GQL
    end

    it "returns only contracts on that billing entity" do
      expect(execution["data"]["contracts"]["collection"].map { it["id"] }).to eq([matching_contract.id])
    end
  end

  context "with a has_rate_overrides filter" do
    let(:variables) { {hasRateOverrides: true} }

    let(:query) do
      <<~GQL
        query($hasRateOverrides: Boolean) {
          contracts(limit: 5, hasRateOverrides: $hasRateOverrides) {
            collection { id }
          }
        }
      GQL
    end

    before do
      card = create(:contract_rate_card, organization:, contract: active_contract)
      create(:rate_phase, organization:, plan_rate_card: nil, contract_rate_card: card, rate_override: create(:rate_override, organization:))
    end

    it "returns only contracts carrying a rate override" do
      expect(execution["data"]["contracts"]["collection"].map { it["id"] }).to eq([active_contract.id])
    end
  end

  context "with a sync_from_plan filter" do
    let(:query) do
      <<~GQL
        query($syncFromPlan: Boolean) {
          contracts(limit: 5, syncFromPlan: $syncFromPlan) {
            collection { id syncFromPlan }
          }
        }
      GQL
    end

    let!(:plan_contract) do
      create(:contract, organization:, catalog_plan: create(:catalog_plan, organization:))
    end

    context "when true" do
      let(:variables) { {syncFromPlan: true} }

      it "returns only contracts that follow a plan" do
        expect(execution["data"]["contracts"]["collection"]).to eq([{"id" => plan_contract.id, "syncFromPlan" => true}])
      end
    end

    context "when false" do
      let(:variables) { {syncFromPlan: false} }

      it "returns only contracts that follow no plan" do
        expect(execution["data"]["contracts"]["collection"].map { it["id"] })
          .to match_array([active_contract.id, pending_contract.id])
      end
    end

    context "when null" do
      let(:variables) { {syncFromPlan: nil} }

      it "does not filter" do
        expect(execution["data"]["contracts"]["collection"].map { it["id"] })
          .to match_array([active_contract.id, pending_contract.id, plan_contract.id])
      end
    end
  end

  context "with a search term" do
    let(:variables) { {searchTerm: "needle"} }
    let!(:matching_contract) { create(:contract, organization:, external_id: "needle-1") }

    let(:query) do
      <<~GQL
        query($searchTerm: String) {
          contracts(limit: 5, searchTerm: $searchTerm) {
            collection { id }
          }
        }
      GQL
    end

    it "returns only the matching contracts" do
      expect(execution["data"]["contracts"]["collection"].map { it["id"] }).to eq([matching_contract.id])
    end
  end

  context "when the applied rate cards are requested for several contracts" do
    let(:query) do
      <<~GQL
        query {
          contracts(limit: 10) {
            collection { id appliedRateCardsCount appliedRateCards { id rateCard { id } } }
          }
        }
      GQL
    end

    before do
      [active_contract, pending_contract].each do |c|
        create(:contract_rate_card, organization:, contract: c)
      end
    end

    def count_queries(table)
      queries = []
      sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        queries << payload[:sql] if payload[:sql].include?(%("#{table}"))
      end
      yield
      queries
    ensure
      ActiveSupport::Notifications.unsubscribe(sub)
    end

    it "loads the cards in one query, not one per contract" do
      cards_queries = count_queries("contract_rate_cards") { execution }

      # The clock's history-existence query also mentions contract_rate_cards.
      expect(cards_queries.count { it.include?('"contract_rate_cards"."contract_id"') }).to eq(1)
      counts = execution["data"]["contracts"]["collection"].map { it["appliedRateCardsCount"] }
      expect(counts.sum).to eq(2)
    end
  end

  context "when the taxes are requested for several contracts" do
    let(:query) do
      <<~GQL
        query {
          contracts(limit: 10) {
            collection { id taxes { code } }
          }
        }
      GQL
    end
    let(:taxes) { create_list(:tax, 2, organization:) }

    before do
      # Linked oldest first, the reverse of the listed order.
      create(:contract_applied_tax, contract: active_contract, tax: taxes.first, created_at: 2.minutes.ago)
      create(:contract_applied_tax, contract: active_contract, tax: taxes.second, created_at: 1.minute.ago)
      create(:contract_applied_tax, contract: pending_contract, tax: taxes.first)
      # A discarded tax whose link was kept.
      create(:contract_applied_tax, contract: pending_contract, tax: create(:tax, organization:)).tax.discard!
    end

    it "lists each contract's kept taxes, the latest linked first, reading the links and taxes once" do
      queries = capture_sql { execution }

      expect(execution["data"]["contracts"]["collection"].to_h { [it["id"], it["taxes"].pluck("code")] }).to eq(
        active_contract.id => [taxes.second.code, taxes.first.code],
        pending_contract.id => [taxes.first.code]
      )
      expect(queries.grep(/FROM "contracts_taxes"/).size).to eq(1)
      expect(queries.grep(/FROM "taxes"/).size).to eq(1)
    end
  end

  context "when the currency is requested for several contracts" do
    let(:query) { "query { contracts(limit: 10) { collection { id currency } } }" }
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
    let!(:active_contract) { create(:contract, organization:, customer:, currency: "GBP") }
    let!(:pending_contract) { create(:contract, :pending, organization:, catalog_plan:) }
    let(:currencies) { execution["data"]["contracts"]["collection"].to_h { [it["id"], it["currency"]] } }

    it "reads the stored currency without loading the plans" do
      queries = capture_sql { currencies }

      expect(currencies).to eq(active_contract.id => "GBP", pending_contract.id => "USD")
      expect(queries.grep(/FROM "(catalog_plans)"/)).to be_empty
    end

    context "when contracts have no stored currency" do
      before do
        without_currency = create_list(:customer, 2, organization:, currency: nil)
        without_currency.each { create(:contract, organization:, customer: it, currency: nil) }
        create_list(:contract, 2, organization:, catalog_plan:, currency: nil)
        create(:contract, organization:, currency: nil)
      end

      it "falls back to the plan's, the customer's, then the organization's, reading each table once" do
        queries = capture_sql { currencies }

        expect(currencies.values.tally).to eq("GBP" => 1, "USD" => 5, "EUR" => 1)
        expect(queries.grep(/FROM "catalog_plans"/).size).to eq(1)
        expect(queries.grep(/FROM "customers"/).size).to eq(1)
      end
    end
  end

  context "when the plan metadata is requested for several contracts" do
    let(:query) do
      <<~GQL
        query {
          contracts(limit: 10) {
            collection { id plan { code metadata { key value } } }
          }
        }
      GQL
    end

    before do
      2.times do
        catalog_plan = create(:catalog_plan, organization:)
        create(:item_metadata, owner: catalog_plan, organization:, value: {"tier" => catalog_plan.code})
        create(:contract, organization:, customer:, catalog_plan:)
      end
    end

    it "loads the metadata in one query, not one per plan" do
      expect(capture_sql { execution }.grep(/FROM "item_metadata"/).size).to eq(1)
      plans = execution["data"]["contracts"]["collection"].filter_map { it["plan"] }
      expect(plans.size).to eq(2)
      expect(plans.map { it["metadata"] }).to eq(plans.map { [{"key" => "tier", "value" => it["code"]}] })
    end
  end

  context "when the connections are requested for several contracts" do
    let(:query) do
      <<~GQL
        query {
          contracts(limit: 10) {
            collection { id connections { category behavior code } }
          }
        }
      GQL
    end
    let(:pinned_payment) { create(:gocardless_customer, customer:, code: "gocardless_eu") }
    let(:other_customer) { create(:customer, organization:) }
    let(:other_contract) { create(:contract, organization:, customer: other_customer) }
    let(:pinned_accounting) { create(:netsuite_customer, customer: other_customer, code: "netsuite_us") }
    let(:inheriting_contract) { create(:contract, organization:, customer:) }

    before do
      create(:stripe_customer, customer:, code: "stripe_default", is_default: true)
      create(:billing_object_connection, owner: active_contract, category: "payment", behavior: "specific", payment_provider_customer: pinned_payment)
      create(:billing_object_connection, owner: pending_contract, category: "tax", behavior: "skip")
      create(:billing_object_connection, owner: other_contract, category: "accounting", behavior: "specific", integration_customer: pinned_accounting)
      inheriting_contract
    end

    it "returns the routing of each contract" do
      inherited = %w[payment tax accounting crm].index_with { {"behavior" => "inherit", "code" => nil} }
      routing = execution["data"]["contracts"]["collection"].to_h do |contract|
        [contract["id"], contract["connections"].to_h { [it["category"], it.except("category")] }]
      end

      expect(routing).to eq(
        active_contract.id => inherited.merge("payment" => {"behavior" => "specific", "code" => "gocardless_eu"}),
        pending_contract.id => inherited.merge("tax" => {"behavior" => "skip", "code" => nil}),
        other_contract.id => inherited.merge("accounting" => {"behavior" => "specific", "code" => "netsuite_us"}),
        inheriting_contract.id => inherited.merge("payment" => {"behavior" => "inherit", "code" => "stripe_default"})
      )
    end

    it "loads the connections in batches, not one query per contract" do
      sql = capture_sql { execution }

      expect(execution["data"]["contracts"]["collection"].size).to eq(4)
      expect(sql.grep(/FROM "billing_object_connections"/).size).to eq(1)
      # The connections of the customers, then those pinned by the overrides.
      expect(sql.grep(/FROM "payment_provider_customers"/).size).to eq(2)
      expect(sql.grep(/FROM "integration_customers"/).size).to eq(2)
    end
  end
end
