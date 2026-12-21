# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Entitlement::ContractEntitlementsResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {contractId: contract_id, **pagination}
    )
  end

  let(:pagination) { {} }

  let(:required_permission) { "contracts:view" }
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:contract_id) { contract.id }

  let(:seats) { create(:feature, organization:, code: "seats", name: "Seats", description: "Users") }
  let(:max) { create(:privilege, organization:, feature: seats, code: "max", name: "Max", value_type: "integer", created_at: 3.days.ago) }
  let(:admins) { create(:privilege, organization:, feature: seats, code: "admins", name: nil, value_type: "integer", created_at: 1.day.ago) }
  let(:api) { create(:feature, organization:, code: "api", name: "API", description: nil) }
  let(:api_enabled) { create(:privilege, organization:, feature: api, code: "enabled", name: "Enabled", value_type: "boolean") }
  let(:storage) { create(:feature, organization:, code: "storage", name: "Storage", description: "Files") }
  let(:tier) do
    create(:privilege, organization:, feature: storage, code: "tier", name: "Tier", value_type: "select", config: {select_options: %w[small large]})
  end
  let(:sso) { create(:feature, organization:, code: "sso", name: "SSO", description: nil) }

  let(:query) do
    <<~GQL
      query($contractId: ID!) {
        contractEntitlements(contractId: $contractId) {
          collection {
            code name description source
            privileges { code name valueType config { selectOptions } value planValue source }
          }
        }
      }
    GQL
  end

  before do
    # A plan feature the contract overrides: placed by its plan row, three days old.
    seats_plan = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats, created_at: 3.days.ago)
    create(:entitlement_value, organization:, entitlement: seats_plan, privilege: max, value: 50)
    create(:entitlement_value, organization:, entitlement: seats_plan, privilege: admins, value: 3)
    seats_contract = create(:entitlement, :contract, organization:, contract:, feature: seats)
    create(:entitlement_value, organization:, entitlement: seats_contract, privilege: max, value: 80)

    # A feature only the plan grants, two days old.
    api_plan = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: api, created_at: 2.days.ago)
    create(:entitlement_value, organization:, entitlement: api_plan, privilege: api_enabled, value: true)

    # A feature only the contract grants, one day old.
    storage_contract = create(:entitlement, :contract, organization:, contract:, feature: storage, created_at: 1.day.ago)
    create(:entitlement_value, organization:, entitlement: storage_contract, privilege: tier, value: "large")

    # The newest plan feature, removed on the contract.
    create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso, created_at: 1.hour.ago)
    create(:subscription_feature_removal, :contract, organization:, contract:, feature: sso)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it do
    expect(described_class).to accept_argument(:contract_id).of_type("ID!")
    expect(described_class).to accept_argument(:page).of_type("Int")
    expect(described_class).to accept_argument(:limit).of_type("Int")
  end

  it "returns the effective entitlements of the contract, newest grant first" do
    expect(execution["data"]["contractEntitlements"]["collection"]).to eq(
      [
        {
          "code" => "storage",
          "name" => "Storage",
          "description" => "Files",
          "source" => "contract",
          "privileges" => [
            {
              "code" => "tier",
              "name" => "Tier",
              "valueType" => "select",
              "config" => {"selectOptions" => %w[small large]},
              "value" => "large",
              "planValue" => nil,
              "source" => "contract"
            }
          ]
        },
        {
          "code" => "api",
          "name" => "API",
          "description" => nil,
          "source" => "plan",
          "privileges" => [
            {
              "code" => "enabled",
              "name" => "Enabled",
              "valueType" => "boolean",
              "config" => {"selectOptions" => nil},
              "value" => "true",
              "planValue" => "true",
              "source" => "plan"
            }
          ]
        },
        {
          "code" => "seats",
          "name" => "Seats",
          "description" => "Users",
          "source" => "plan",
          "privileges" => [
            {
              "code" => "admins",
              "name" => nil,
              "valueType" => "integer",
              "config" => {"selectOptions" => nil},
              "value" => "3",
              "planValue" => "3",
              "source" => "plan"
            },
            {
              "code" => "max",
              "name" => "Max",
              "valueType" => "integer",
              "config" => {"selectOptions" => nil},
              "value" => "80",
              "planValue" => "50",
              "source" => "contract"
            }
          ]
        }
      ]
    )
  end

  it "returns the same sources as the REST v2 serializer" do
    rest_payloads = Entitlement::SubscriptionEntitlement.for_contract(contract).map do
      V2::ContractEntitlementSerializer.new(it).serialize
    end
    collection = execution["data"]["contractEntitlements"]["collection"]

    expect(collection.map { [it["code"], it["source"]] })
      .to eq(rest_payloads.map { [it[:feature_code], it[:source]] })
    expect(collection.map { |e| e["privileges"].map { [it["code"], it["source"]] } })
      .to eq(rest_payloads.map { |p| p[:values].map { [it[:privilege_code], it[:source]] } })
    expect(collection.map { [it["code"], it["source"]] })
      .to eq([%w[storage contract], %w[api plan], %w[seats plan]])
    expect(collection.last["privileges"].map { [it["code"], it["source"]] })
      .to eq([%w[admins plan], %w[max contract]])
  end

  context "when the query asks for the collection metadata" do
    let(:query) do
      <<~GQL
        query($contractId: ID!) {
          contractEntitlements(contractId: $contractId) {
            collection { code }
            metadata { currentPage totalCount totalPages limitValue }
          }
        }
      GQL
    end

    it "returns one page of the default size" do
      # storage, api and seats; sso is removed on the contract. 25 is the Kaminari default.
      expect(execution["errors"]).to be_nil
      expect(execution["data"]["contractEntitlements"]["metadata"]).to eq(
        "currentPage" => 1,
        "totalCount" => 3,
        "totalPages" => 1,
        "limitValue" => 25
      )
    end

    context "when the contract has no entitlement" do
      let(:contract_id) { create(:contract, organization:, customer:).id }

      it "returns an empty page" do
        expect(execution["errors"]).to be_nil
        expect(execution["data"]["contractEntitlements"]["collection"]).to eq([])
        expect(execution["data"]["contractEntitlements"]["metadata"]).to include("currentPage" => 1, "totalCount" => 0)
      end
    end
  end

  context "when the query asks for a page" do
    let(:query) do
      <<~GQL
        query($contractId: ID!, $page: Int, $limit: Int) {
          contractEntitlements(contractId: $contractId, page: $page, limit: $limit) {
            collection { code source privileges { code value } }
            metadata { currentPage totalCount totalPages limitValue }
          }
        }
      GQL
    end
    let(:pagination) { {page: 2, limit: 2} }
    let(:pages) do
      [1, 2].map do |page|
        execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query:,
          variables: {contractId: contract_id, page:, limit: 2}
        ).dig("data", "contractEntitlements")
      end
    end

    context "with a limit of zero" do
      let(:pagination) { {limit: 0} }

      it "returns a validation error on the limit" do
        expect_unprocessable_entity(execution, details: {limit: ["value_is_out_of_range"]})
      end
    end

    it "returns the requested page with the effective entitlements of its features" do
      # storage, api and seats in pages of 2: the second page holds seats, with the contract value of max
      expect(execution["errors"]).to be_nil
      expect(execution["data"]["contractEntitlements"]).to eq(
        "collection" => [
          {"code" => "seats", "source" => "plan", "privileges" => [{"code" => "admins", "value" => "3"}, {"code" => "max", "value" => "80"}]}
        ],
        "metadata" => {"currentPage" => 2, "totalCount" => 3, "totalPages" => 2, "limitValue" => 2}
      )
    end

    it "returns every entitlement once across the pages, in the order of the whole list" do
      expect(pages.flat_map { |page| page["collection"].map { it["code"] } }).to eq(%w[storage api seats])
      expect(pages.map { it["metadata"]["currentPage"] }).to eq([1, 2])
    end
  end

  context "when a feature of the contract has no name" do
    let(:unnamed) { create(:feature, organization:, code: "unnamed", name: nil) }

    before { create(:entitlement, :contract, organization:, contract:, feature: unnamed) }

    it "returns it with a null name, next to the named features" do
      collection = execution["data"]["contractEntitlements"]["collection"]

      expect(execution["errors"]).to be_nil
      expect(collection.map { [it["code"], it["name"]] })
        .to eq([["unnamed", nil], %w[storage Storage], %w[api API], %w[seats Seats]])
    end
  end

  context "when another contract of the same customer has its own entitlements" do
    let(:other_feature) { create(:feature, organization:, code: "other", name: "Other") }

    before do
      other_contract = create(:contract, organization:, customer:, catalog_plan:)
      create(:entitlement, :contract, organization:, contract: other_contract, feature: other_feature)
      other_seats = create(:entitlement, :contract, organization:, contract: other_contract, feature: seats)
      create(:entitlement_value, organization:, entitlement: other_seats, privilege: max, value: 99)
    end

    it "returns only the entitlements of the queried contract" do
      collection = execution["data"]["contractEntitlements"]["collection"]

      expect(collection.map { it["code"] }).to eq(%w[storage api seats])
      expect(collection.last["privileges"].find { it["code"] == "max" }["value"]).to eq("80")
    end
  end

  context "when the contract is pending" do
    let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }

    it "returns its entitlements" do
      expect(execution["data"]["contractEntitlements"]["collection"].map { it["code"] }).to eq(%w[storage api seats])
    end
  end

  context "when the contract is terminated" do
    let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }

    it "returns its entitlements" do
      expect(execution["data"]["contractEntitlements"]["collection"].map { it["code"] }).to eq(%w[storage api seats])
    end
  end

  context "when the contract belongs to another organization" do
    let(:contract_id) do
      other_organization = create(:organization)
      create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization)).id
    end

    it "returns a not found error on the contract" do
      expect_graphql_error(result: execution, message: "Resource not found", details: {contract: ["not_found"]})
    end
  end

  context "when the contract does not exist" do
    let(:contract_id) { SecureRandom.uuid }

    it "returns a not found error on the contract" do
      expect_graphql_error(result: execution, message: "Resource not found", details: {contract: ["not_found"]})
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: organization.feature_flags - ["product_catalog"]) }

    it "returns a feature unavailable error" do
      expect(execution["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
    end
  end
end
