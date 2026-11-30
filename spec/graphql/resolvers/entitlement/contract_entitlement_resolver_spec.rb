# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Entitlement::ContractEntitlementResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {contractId: contract_id, featureCode: feature_code}
    )
  end

  let(:required_permission) { "contracts:view" }
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:contract_id) { contract.id }
  let(:feature_code) { "seats" }

  let(:seats) { create(:feature, organization:, code: "seats", name: "Seats", description: "Users") }
  let(:max) { create(:privilege, organization:, feature: seats, code: "max", name: "Max", value_type: "integer", created_at: 2.days.ago) }
  let(:admins) { create(:privilege, organization:, feature: seats, code: "admins", name: nil, value_type: "integer", created_at: 1.day.ago) }
  let(:sso) { create(:feature, organization:, code: "sso", name: "SSO", description: nil) }

  let(:query) do
    <<~GQL
      query($contractId: ID!, $featureCode: String!) {
        contractEntitlement(contractId: $contractId, featureCode: $featureCode) {
          code name description source
          privileges { code name valueType config { selectOptions } value planValue source }
        }
      }
    GQL
  end

  before do
    seats_plan = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats)
    create(:entitlement_value, organization:, entitlement: seats_plan, privilege: max, value: 50)
    create(:entitlement_value, organization:, entitlement: seats_plan, privilege: admins, value: 3)
    seats_contract = create(:entitlement, :contract, organization:, contract:, feature: seats)
    create(:entitlement_value, organization:, entitlement: seats_contract, privilege: max, value: 80)

    create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso)
    create(:subscription_feature_removal, :contract, organization:, contract:, feature: sso)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it do
    expect(described_class).to accept_argument(:contract_id).of_type("ID!")
    expect(described_class).to accept_argument(:feature_code).of_type("String!")
  end

  it "returns the effective entitlement of the feature on the contract" do
    expect(execution["data"]["contractEntitlement"]).to eq(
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
    )
  end

  context "when only the contract grants the feature" do
    let(:feature_code) { "storage" }
    let(:storage) { create(:feature, organization:, code: "storage", name: "Storage", description: "Files") }
    let(:tier) do
      create(:privilege, organization:, feature: storage, code: "tier", name: "Tier", value_type: "select", config: {select_options: %w[small large]})
    end

    before do
      storage_contract = create(:entitlement, :contract, organization:, contract:, feature: storage)
      create(:entitlement_value, organization:, entitlement: storage_contract, privilege: tier, value: "large")
    end

    it "returns the contract entitlement without plan values" do
      expect(execution["data"]["contractEntitlement"]).to eq(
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
      )
    end
  end

  context "when the contract values a privilege the plan does not value" do
    let(:region) { create(:privilege, organization:, feature: seats, code: "region", name: "Region", value_type: "string", created_at: 1.hour.ago) }

    before do
      seats_contract = Entitlement::Entitlement.find_by!(contract:, entitlement_feature_id: seats.id)
      create(:entitlement_value, organization:, entitlement: seats_contract, privilege: region, value: "eu")
    end

    it "returns the privilege from the contract without a plan value, the feature staying on the plan" do
      entitlement = execution["data"]["contractEntitlement"]

      expect(entitlement["source"]).to eq("plan")
      expect(entitlement["privileges"]).to eq(
        [
          {
            "code" => "region",
            "name" => "Region",
            "valueType" => "string",
            "config" => {"selectOptions" => nil},
            "value" => "eu",
            "planValue" => nil,
            "source" => "contract"
          },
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
      )
    end
  end

  context "when the feature has no name" do
    let(:feature_code) { "unnamed" }

    before do
      unnamed = create(:feature, organization:, code: "unnamed", name: nil)
      create(:entitlement, :contract, organization:, contract:, feature: unnamed)
    end

    it "returns it with a null name" do
      expect(execution["errors"]).to be_nil
      expect(execution["data"]["contractEntitlement"]).to include("code" => "unnamed", "name" => nil, "source" => "contract")
    end
  end

  context "when the feature code is unknown" do
    let(:feature_code) { "unknown" }

    it "returns a not found error on the feature" do
      expect_graphql_error(result: execution, message: "Resource not found", details: {feature: ["not_found"]})
    end
  end

  context "when the feature is neither on the plan nor on the contract" do
    let(:feature_code) { create(:feature, organization:, code: "storage").code }

    it "returns a not found error on the feature" do
      expect_graphql_error(result: execution, message: "Resource not found", details: {feature: ["not_found"]})
    end
  end

  context "when the plan feature is removed on the contract" do
    let(:feature_code) { "sso" }

    it "returns a not found error on the feature" do
      expect_graphql_error(result: execution, message: "Resource not found", details: {feature: ["not_found"]})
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
