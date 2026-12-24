# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Entitlement::UpdateContractEntitlement do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  # The organization factory also creates a webhook endpoint.
  let_it_be(:organization) { create(:organization, feature_flags: %w[product_catalog]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:seats) { create(:feature, organization:, code: "seats", name: "Seats", description: "Users") }
  let_it_be(:max) { create(:privilege, organization:, feature: seats, code: "max", name: "Max", value_type: "integer", created_at: 2.days.ago) }
  let_it_be(:admins) { create(:privilege, organization:, feature: seats, code: "admins", name: nil, value_type: "integer", created_at: 1.day.ago) }

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature_code) { "seats" }
  let(:privileges) { [{privilegeCode: "max", value: "60"}] }

  let(:input) { {contractId: contract.id, entitlement: {featureCode: feature_code, privileges:}} }

  let(:mutation) do
    <<~GQL
      mutation($input: UpdateContractEntitlementInput!) {
        updateContractEntitlement(input: $input) {
          code name description source
          privileges { code name valueType config { selectOptions } value planValue source }
        }
      }
    GQL
  end

  def sent_webhooks
    ActiveJob::Base.queue_adapter.enqueued_jobs
      .select { it[:job] == SendWebhookJob }
      .map { ActiveJob::Arguments.deserialize(it[:args]).first }
  end

  def execute(privileges)
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {contractId: contract.id, entitlement: {featureCode: feature_code, privileges:}}}
    )
  end

  def privilege_rows(result)
    result["data"]["updateContractEntitlement"]["privileges"].map { [it["code"], it["value"], it["planValue"], it["source"]] }
  end

  def effective_values
    Entitlement::SubscriptionEntitlement.for_contract(contract).find { it.code == "seats" }
      &.privileges&.to_h { [it.code, it.value] }
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it do
    expect(described_class).to accept_argument(:contract_id).of_type("ID!")
    expect(described_class).to accept_argument(:entitlement).of_type("ContractEntitlementInput!")
  end

  context "when the catalog plan grants the feature" do
    let(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }

    before do
      create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: max, value: "50")
      create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: admins, value: "3")
      # Other features of the contract, before and after seats, which the mutation must not return.
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: create(:feature, organization:, code: "sso"))
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: create(:feature, organization:, code: "storage"), created_at: 1.day.ago)
    end

    context "with every privilege of the feature" do
      let(:privileges) { [{privilegeCode: "max", value: "60"}, {privilegeCode: "admins", value: "3"}] }

      it "returns the contract entitlement with every value sent pinned next to the plan value" do
        expect(execution["data"]["updateContractEntitlement"]).to eq(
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
              "source" => "contract"
            },
            {
              "code" => "max",
              "name" => "Max",
              "valueType" => "integer",
              "config" => {"selectOptions" => nil},
              "value" => "60",
              "planValue" => "50",
              "source" => "contract"
            }
          ]
        )
        expect(contract.entitlement_removals.reload).to be_empty
      end
    end

    context "with a value equal to the plan value" do
      let(:privileges) { [{privilegeCode: "max", value: "50"}, {privilegeCode: "admins", value: "3"}] }

      it "pins every value sent as a contract value" do
        expect(privilege_rows(execution)).to eq([["admins", "3", "3", "contract"], ["max", "50", "50", "contract"]])
        expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to match_array([["max", "50"], ["admins", "3"]])
      end
    end

    context "with a null value on a plan privilege" do
      let(:privileges) { [{privilegeCode: "max", value: nil}, {privilegeCode: "admins", value: "3"}] }

      # The GraphQL contract entitlement leaves a removed privilege out, as the subscription one does.
      it "removes the plan value from the contract" do
        expect(privilege_rows(execution)).to eq([["admins", "3", "3", "contract"]])
        expect(effective_values).to eq("admins" => "3")
        expect(contract.entitlement_removals.reload.map { [it.entitlement_feature_id, it.entitlement_privilege_id] })
          .to eq([[nil, max.id]])
      end

      context "when the plan value is already removed" do
        before { execute(privileges) }

        it "keeps it removed with no error" do
          expect(execution["errors"]).to be_nil
          expect(privilege_rows(execution)).to eq([["admins", "3", "3", "contract"]])
          expect(contract.entitlement_removals.reload.map(&:entitlement_privilege_id)).to eq([max.id])
        end
      end
    end

    context "with a null value on every plan privilege" do
      let(:privileges) { [{privilegeCode: "max", value: nil}, {privilegeCode: "admins", value: nil}] }

      it "removes both plan values and sends one contract_entitlement.updated webhook" do
        expect(privilege_rows(execution)).to eq([])
        expect(contract.entitlements.reload).to be_empty
        expect(sent_webhooks).to eq(["contract_entitlement.updated"])
      end
    end

    context "with a null value on a privilege the plan does not set" do
      let(:privileges) { [{privilegeCode: "label", value: nil}] }

      before { create(:privilege, organization:, feature: seats, code: "label", value_type: "string") }

      it "returns value_is_mandatory and changes nothing" do
        expect_unprocessable_entity(execution, details: {labelPrivilegeValue: ["value_is_mandatory"]})
        expect(contract.entitlements.reload).to be_empty
        expect(contract.entitlement_removals.reload).to be_empty
      end
    end

    context "with a plan privilege left out" do
      before { execute([{privilegeCode: "max", value: nil}, {privilegeCode: "admins", value: "5"}]) }

      it "brings it back to the plan value and drops its pin or removal" do
        result = execute([{privilegeCode: "admins", value: "5"}])

        expect(privilege_rows(result)).to eq([["admins", "5", "3", "contract"], ["max", "50", "50", "plan"]])
        expect(contract.entitlement_removals.reload).to be_empty
      end
    end

    context "when the ticket example sends no privileges after a pin and a removal" do
      let(:privileges) { [] }

      before { execute([{privilegeCode: "admins", value: "5"}, {privilegeCode: "max", value: nil}]) }

      it "returns every privilege to the plan value" do
        expect(privilege_rows(execution)).to eq([["admins", "3", "3", "plan"], ["max", "50", "50", "plan"]])
        expect(contract.entitlement_removals.reload).to be_empty
        expect(contract.entitlements.reload.flat_map(&:values)).to be_empty
      end
    end

    context "with every plan privilege sent" do
      let(:privileges) { [{privilegeCode: "max", value: "60"}, {privilegeCode: "admins", value: "3"}] }

      it "sends one contract_entitlement.updated webhook" do
        execution

        expect(sent_webhooks).to eq(["contract_entitlement.updated"])
      end

      context "when the same input was already sent" do
        before do
          execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permission,
            query: mutation,
            variables: {input:}
          )
          ActiveJob::Base.queue_adapter.enqueued_jobs.clear
        end

        it "sends no webhook" do
          expect(execution["data"]["updateContractEntitlement"]["code"]).to eq("seats")
          expect(sent_webhooks).to be_empty
        end
      end
    end
  end

  context "when the feature does not apply to the contract" do
    it "returns a not found error on the feature and grants nothing" do
      expect_not_found(execution, details: {feature: ["not_found"]})
      expect(contract.entitlements.reload).to be_empty
      expect(sent_webhooks).to be_empty
    end
  end

  context "when the plan feature is removed from the contract" do
    let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats) }

    before do
      plan_entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats)
      create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: max, value: "50")
      removal
    end

    it "returns a not found error on the feature and keeps the removal" do
      expect_not_found(execution, details: {feature: ["not_found"]})
      expect(removal.reload).not_to be_discarded
      expect(contract.entitlements.reload).to be_empty
      expect(sent_webhooks).to be_empty
    end
  end

  context "when the feature is only granted by the contract" do
    before do
      contract_entitlement = create(:entitlement, :contract, organization:, contract:, feature: seats)
      create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: max, value: "60")
    end

    context "with a contract-only privilege left out" do
      let(:privileges) { [{privilegeCode: "admins", value: "2"}] }

      it "drops it" do
        expect(privilege_rows(execution)).to eq([["admins", "2", nil, "contract"]])
        expect(effective_values).to eq("admins" => "2")
      end
    end

    context "with no privileges" do
      let(:privileges) { [] }

      it "keeps the feature with no values" do
        expect(execution["data"]["updateContractEntitlement"]).to include("code" => "seats", "source" => "contract", "privileges" => [])
        expect(contract.entitlements.reload.map(&:feature)).to eq([seats])
      end
    end
  end

  context "when the contract is terminated" do
    let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }

    it "returns a validation error and changes nothing" do
      expect_unprocessable_entity(execution, details: {base: ["contract_not_editable"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "with an invalid value" do
    let(:privileges) { [{privilegeCode: "max", value: "many"}] }

    before { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }

    it "returns the privilege value validation error" do
      expect_unprocessable_entity(execution, details: {maxPrivilegeValue: ["value_is_invalid"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "with an empty value" do
    let(:privileges) { [{privilegeCode: "label", value: ""}] }

    before do
      create(:privilege, organization:, feature: seats, code: "label", value_type: "string")
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats)
    end

    it "returns the privilege value validation error" do
      expect_unprocessable_entity(execution, details: {labelPrivilegeValue: ["value_is_mandatory"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "with a repeated privilege code" do
    let(:privileges) { [{privilegeCode: "max", value: "60"}, {privilegeCode: "admins", value: "3"}, {privilegeCode: "max", value: "70"}] }

    it "returns value_already_exist on the repeated privilege" do
      expect_unprocessable_entity(execution, details: {"privileges[2].privilegeCode": ["value_already_exist"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "with more values than a feature allows" do
    let(:privileges) do
      create_list(:privilege, 51, organization:, feature: seats, value_type: "integer")
        .map { {privilegeCode: it.code, value: "1"} }
    end

    before { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }

    it "returns too_many_values" do
      expect_unprocessable_entity(execution, details: {"entitlements.seats": ["too_many_values"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "when the contract belongs to another organization" do
    let(:contract) { create(:contract, catalog_plan: create(:catalog_plan)) }

    it "returns a not found error on the contract" do
      expect_not_found(execution, details: {contract: ["not_found"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "when the feature code is unknown" do
    let(:feature_code) { "unknown" }

    it "returns a not found error on the feature" do
      expect_not_found(execution, details: {feature: ["not_found"]})
    end
  end

  context "when the privilege code is unknown" do
    let(:privileges) { [{privilegeCode: "unknown", value: "1"}] }

    before { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }

    it "returns a not found error on the privilege" do
      expect_not_found(execution, details: {privilege: ["not_found"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "when the organization is not on the product catalog", product_catalog: false do
    let(:organization) { create(:organization, feature_flags: []) }
    let(:membership) { create(:membership, organization:) }
    let(:customer) { create(:customer, organization:) }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:seats) { create(:feature, organization:, code: "seats", name: "Seats") }

    before { create(:privilege, organization:, feature: seats, code: "max", value_type: "integer") }

    it "returns a feature unavailable error" do
      expect(execution["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
    end
  end
end
