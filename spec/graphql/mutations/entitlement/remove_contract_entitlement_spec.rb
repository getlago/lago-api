# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Entitlement::RemoveContractEntitlement do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let(:required_permission) { "contracts:update" }
  # The organization factory also creates a webhook endpoint.
  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog] }
  let(:membership) { create(:membership, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature) { create(:feature, organization:, code: "sso") }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max", value_type: "integer") }
  let(:feature_code) { feature.code }

  let(:input) { {contractId: contract.id, featureCode: feature_code} }

  let(:mutation) do
    <<~GQL
      mutation($input: RemoveContractEntitlementInput!) {
        removeContractEntitlement(input: $input) {
          featureCode
        }
      }
    GQL
  end

  def sent_webhooks
    ActiveJob::Base.queue_adapter.enqueued_jobs
      .select { it[:job] == SendWebhookJob }
      .map { ActiveJob::Arguments.deserialize(it[:args]).first }
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  context "when the catalog plan grants the feature" do
    let(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }

    before { create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege:, value: "10") }

    it "removes the feature from the contract and stores a feature removal" do
      expect(Entitlement::SubscriptionEntitlement.for_contract(contract).map(&:code)).to eq(["sso"])

      expect(execution["data"]["removeContractEntitlement"]).to eq("featureCode" => "sso")
      expect(Entitlement::SubscriptionEntitlement.for_contract(contract)).to be_empty
      expect(contract.entitlement_removals.reload.map { [it.entitlement_feature_id, it.entitlement_privilege_id] }).to eq([[feature.id, nil]])
    end

    context "with the entitlement_events flag" do
      let(:feature_flags) { %w[product_catalog entitlement_events] }

      # The entitlement as it applied before the removal: the plan value only.
      let(:render) do
        {
          lago_contract_id: contract.id,
          feature_code: "sso",
          source: "plan",
          values: [{privilege_code: "max", value: 10, plan_value: 10, source: "plan"}]
        }
      end

      it "sends one contract_entitlement.deleted webhook after commit" do
        expect { execution }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("contract_entitlement.deleted", contract, {contract_entitlement: render})

        expect(sent_webhooks).to eq(["contract_entitlement.deleted"])
      end
    end
  end

  context "when only the contract grants the feature" do
    let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }
    let(:contract_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: "20") }

    before { contract_value }

    it "discards the entitlement and its values and stores no feature removal" do
      expect(execution["data"]["removeContractEntitlement"]).to eq("featureCode" => "sso")
      expect(contract_entitlement.reload).to be_discarded
      expect(contract_value.reload).to be_discarded
      expect(contract.entitlement_removals.reload).to be_empty
      expect(Entitlement::SubscriptionEntitlement.for_contract(contract)).to be_empty
    end
  end

  context "when the contract is terminated" do
    let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }
    let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }

    before { contract_entitlement }

    it "returns a validation error and changes nothing" do
      expect_unprocessable_entity(execution, details: {base: ["contract_not_editable"]})
      expect(contract_entitlement.reload).not_to be_discarded
      expect(contract.entitlement_removals.reload).to be_empty
    end
  end

  context "when the contract belongs to another organization" do
    let(:contract) { create(:contract, catalog_plan: create(:catalog_plan)) }

    before { create(:entitlement, :contract, organization: contract.organization, contract:, feature: create(:feature, organization: contract.organization, code: "sso")) }

    it "returns a not found error on the contract" do
      expect_not_found(execution, details: {contract: ["not_found"]})
      expect(contract.entitlements.reload.map(&:discarded?)).to eq([false])
    end
  end

  context "when the contract does not exist" do
    let(:input) { {contractId: SecureRandom.uuid, featureCode: feature_code} }

    it "returns a not found error on the contract" do
      expect_not_found(execution, details: {contract: ["not_found"]})
    end
  end

  context "when the feature code is unknown" do
    let(:feature_code) { "unknown" }

    it "returns a not found error on the feature" do
      expect_not_found(execution, details: {feature: ["not_found"]})
    end
  end

  context "when the feature does not apply to the contract" do
    before { feature }

    it "returns a not found error on the feature and stores no removal" do
      expect_not_found(execution, details: {feature: ["not_found"]})
      expect(contract.entitlement_removals.reload).to be_empty
    end
  end

  context "when the organization is not on the product catalog", product_catalog: false do
    let(:feature_flags) { [] }

    it "returns a feature unavailable error" do
      expect(execution["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
    end
  end
end
