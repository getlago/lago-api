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

  def effective_values
    Entitlement::SubscriptionEntitlement.for_contract(contract).find { it.code == "seats" }
      &.privileges&.to_h { [it.code, it.value] }
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it do
    expect(described_class).to accept_argument(:contract_id).of_type("ID!")
    expect(described_class).to accept_argument(:entitlement).of_type("EntitlementInput!")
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

      it "returns the contract entitlement with the contract value next to the plan value" do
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
              "source" => "plan"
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

    context "with a plan privilege left out" do
      it "removes it from the contract with one privilege removal" do
        expect(execution["data"]["updateContractEntitlement"]["privileges"].map { [it["code"], it["value"]] }).to eq([["max", "60"]])
        expect(effective_values).to eq("max" => "60")
        expect(contract.entitlement_removals.reload.map { [it.entitlement_feature_id, it.entitlement_privilege_id] })
          .to eq([[nil, admins.id]])
      end
    end

    context "without privileges" do
      let(:privileges) { nil }

      it "removes every plan privilege and keeps the feature" do
        expect(execution["data"]["updateContractEntitlement"]).to include("code" => "seats", "privileges" => [])
        expect(contract.entitlement_removals.reload.map { [it.entitlement_feature_id, it.entitlement_privilege_id] })
          .to match_array([[nil, max.id], [nil, admins.id]])
      end
    end

    context "with every plan privilege sent" do
      let(:privileges) { [{privilegeCode: "max", value: "60"}, {privilegeCode: "admins", value: "3"}] }

      it "sends one contract_entitlement.updated webhook" do
        execution

        expect(sent_webhooks).to eq(["contract_entitlement.updated"])
      end

      context "with a plan privilege left out" do
        let(:privileges) { [{privilegeCode: "max", value: "60"}] }

        # admins (1 day old) is newer than max (2 days old), so it comes first.
        it "sends the left-out value with a null value in the webhook, and leaves it out of the mutation output" do
          values = [
            {privilege_code: "admins", value: nil, plan_value: 3, source: "contract"},
            {privilege_code: "max", value: 60, plan_value: 50, source: "contract"}
          ]
          contract_entitlement = {lago_contract_id: contract.id, feature_code: "seats", source: "plan", values:}

          expect { execution }.to have_enqueued_job_after_commit(SendWebhookJob)
            .with("contract_entitlement.updated", contract, {contract_entitlement:})

          expect(sent_webhooks).to eq(["contract_entitlement.updated"])
          expect(execution["data"]["updateContractEntitlement"]["privileges"].map { it["code"] }).to eq(["max"])
        end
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
    it "creates it on the contract with the sent values" do
      expect(execution["data"]["updateContractEntitlement"]).to include("code" => "seats", "source" => "contract")
      expect(execution["data"]["updateContractEntitlement"]["privileges"].map { [it["code"], it["value"], it["planValue"], it["source"]] })
        .to eq([["max", "60", nil, "contract"]])
      expect(contract.entitlements.reload.map(&:feature)).to eq([seats])
    end

    it "sends one contract_entitlement.created webhook" do
      execution

      expect(sent_webhooks).to eq(["contract_entitlement.created"])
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

    it "returns the privilege value validation error" do
      expect_unprocessable_entity(execution, details: {maxPrivilegeValue: ["value_is_invalid"]})
      expect(contract.entitlements.reload).to be_empty
    end
  end

  context "with an empty value" do
    let(:privileges) { [{privilegeCode: "label", value: ""}] }

    before { create(:privilege, organization:, feature: seats, code: "label", value_type: "string") }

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
