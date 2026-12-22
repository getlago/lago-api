# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Entitlement::CreateContractEntitlement do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }
  let(:membership) { create(:membership, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:seats) { create(:feature, organization:, code: "seats", name: "Seats", description: "Users") }
  let(:max) { create(:privilege, organization:, feature: seats, code: "max", name: "Max", value_type: "integer") }
  let(:reports) { create(:feature, organization:, code: "reports", name: "Reports") }

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature_code) { "reports" }
  let(:privileges) { [{privilegeCode: "limit", value: "10"}] }
  let(:input) { {contractId: contract.id, entitlement: {featureCode: feature_code, privileges:}} }

  let(:mutation) do
    <<~GQL
      mutation($input: CreateContractEntitlementInput!) {
        createContractEntitlement(input: $input) {
          code source
          privileges { code value planValue source }
        }
      }
    GQL
  end

  before { create(:privilege, organization:, feature: reports, code: "limit", value_type: "integer") }

  def sent_webhooks
    ActiveJob::Base.queue_adapter.enqueued_jobs
      .select { it[:job] == SendWebhookJob }
      .map { ActiveJob::Arguments.deserialize(it[:args]).first }
  end

  def privilege_rows(result)
    result["data"]["createContractEntitlement"]["privileges"].map { [it["code"], it["value"], it["planValue"], it["source"]] }
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it do
    expect(described_class).to accept_argument(:contract_id).of_type("ID!")
    expect(described_class).to accept_argument(:entitlement).of_type("ContractEntitlementInput!")
  end

  context "with a feature the plan lacks" do
    it "grants it with the values pinned and sends one contract_entitlement.created webhook" do
      expect(execution["data"]["createContractEntitlement"]).to include("code" => "reports", "source" => "contract")
      expect(privilege_rows(execution)).to eq([["limit", "10", nil, "contract"]])
      expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to eq([["limit", "10"]])
      expect(sent_webhooks).to eq(["contract_entitlement.created"])
    end
  end

  context "with a plan feature" do
    let(:feature_code) { "seats" }
    let(:privileges) { [{privilegeCode: "max", value: "50"}] }

    before do
      plan_entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats)
      create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: max, value: "50")
    end

    context "when it is removed from the contract" do
      before do
        Entitlement::ContractFeatureRemoveService.call!(contract:, feature_code: "seats")
        ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      end

      it "grants it back with the value pinned, even when equal to the plan value" do
        expect(execution["errors"]).to be_nil
        expect(privilege_rows(execution)).to eq([["max", "50", "50", "contract"]])
        expect(contract.entitlement_removals.reload).to be_empty
        expect(sent_webhooks).to eq(["contract_entitlement.created"])
      end
    end

    context "when it applies" do
      it "returns value_already_exist on feature_code and sends no webhook" do
        expect_unprocessable_entity(execution, details: {featureCode: ["value_already_exist"]})
        expect(sent_webhooks).to be_empty
      end
    end
  end

  context "with a feature already granted to the contract" do
    before do
      Entitlement::ContractEntitlementGrantService.call!(contract:, feature_code: "reports", values: [{privilege_code: "limit", value: "10"}])
    end

    it "returns value_already_exist on feature_code" do
      expect_unprocessable_entity(execution, details: {featureCode: ["value_already_exist"]})
      expect(contract.entitlements.reload.size).to eq(1)
    end
  end

  context "without privileges" do
    let(:privileges) { nil }

    it "grants the feature with no values" do
      expect(execution["data"]["createContractEntitlement"]).to include("code" => "reports", "privileges" => [])
    end
  end

  context "with a repeated privilege code" do
    let(:privileges) { [{privilegeCode: "limit", value: "10"}, {privilegeCode: "limit", value: "20"}] }

    it "returns value_already_exist on the repeated privilege" do
      expect_unprocessable_entity(execution, details: {"privileges[1].privilegeCode": ["value_already_exist"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "with a null value" do
    let(:privileges) { [{privilegeCode: "limit", value: nil}] }

    it "returns value_is_mandatory on the value" do
      expect_unprocessable_entity(execution, details: {"privileges[0].value": ["value_is_mandatory"]})
    end
  end

  context "with an invalid value" do
    let(:privileges) { [{privilegeCode: "limit", value: "10"}, {privilegeCode: "limit2", value: "many"}] }

    before { create(:privilege, organization:, feature: reports, code: "limit2", value_type: "integer") }

    it "returns value_is_invalid on the value" do
      expect_unprocessable_entity(execution, details: {"privileges[1].value": ["value_is_invalid"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "with more values than a feature allows" do
    let(:privileges) do
      create_list(:privilege, 51, organization:, feature: reports, value_type: "integer")
        .map { {privilegeCode: it.code, value: "1"} }
    end

    it "returns too_many_values on privileges" do
      expect_unprocessable_entity(execution, details: {privileges: ["too_many_values"]})
    end
  end

  context "with an unknown feature" do
    let(:feature_code) { "unknown" }

    it "returns not found on the feature" do
      expect_not_found(execution, details: {feature: ["not_found"]})
    end
  end

  context "with an unknown privilege" do
    let(:privileges) { [{privilegeCode: "unknown", value: "1"}] }

    it "returns not found on the privilege" do
      expect_not_found(execution, details: {privilege: ["not_found"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "when the contract is terminated" do
    let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }

    it "returns a validation error and changes nothing" do
      expect_unprocessable_entity(execution, details: {base: ["contract_not_editable"]})
      expect(contract.entitlements.reload).to be_empty
      expect(sent_webhooks).to be_empty
    end
  end

  context "when the contract belongs to another organization" do
    let(:contract) { create(:contract, catalog_plan: create(:catalog_plan)) }

    it "returns not found on the contract" do
      expect_not_found(execution, details: {contract: ["not_found"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "when the organization is not on the product catalog", product_catalog: false do
    let(:organization) { create(:organization, feature_flags: []) }

    it "returns a feature unavailable error" do
      expect(execution["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
    end
  end
end
