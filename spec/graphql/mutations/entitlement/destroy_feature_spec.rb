# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Entitlement::DestroyFeature, :premium do
  subject { execute_query(query:, input:) }

  let(:required_permission) { "features:delete" }
  let(:feature) { create(:feature, organization:) }
  let(:input) { {id: feature.id} }
  let(:query) do
    <<-GQL
      mutation($input: DestroyFeatureInput!) {
        destroyFeature(input: $input) {
          id
          code
          name
          description
        }
      }
    GQL
  end

  let_it_be(:organization) { create_default(:organization) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "features:delete"

  it "destroys a feature" do
    expect { feature }.to change(Entitlement::Feature, :count).by(1)

    result = subject

    result_data = result["data"]["destroyFeature"]

    expect(result_data["id"]).to eq(feature.id)
    expect(result_data["code"]).to eq(feature.code)
    expect(result_data["name"]).to eq(feature.name)
    expect(result_data["description"]).to eq(feature.description)
  end

  context "when the feature has contract removals" do
    let(:privilege) { create(:privilege, feature:) }
    let(:contract) { create(:contract, organization:) }
    let(:feature_removal) { create(:subscription_feature_removal, :contract, contract:, feature:) }
    let(:privilege_removal) { create(:subscription_feature_removal, :contract, contract:, privilege:) }
    let(:other_feature_removal) { create(:subscription_feature_removal, :contract, contract:, feature: create(:feature, organization:)) }

    before do
      feature_removal
      privilege_removal
      other_feature_removal
    end

    it "discards the contract removals of the feature and of its privileges" do
      result = subject

      expect(result["errors"]).to be_nil
      expect(Entitlement::SubscriptionFeatureRemoval.where(contract:)).to eq([other_feature_removal])
    end
  end

  context "when a catalog plan and a contract grant values of the feature" do
    let(:feature) { create(:feature, organization:, code: "seats") }
    let(:privilege) { create(:privilege, feature:, organization:, code: "max", value_type: "integer") }
    let(:catalog_plan) { create(:catalog_plan, organization:, code: "premium") }
    let(:catalog_plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: feature) }
    let(:contract_123) { create(:contract, organization:, catalog_plan:) }
    let(:contract_456) { create(:contract, organization:, catalog_plan:) }

    before do
      # The organization is loaded again by the request: the let_it_be one is frozen.
      Organization.find(organization.id).enable_feature_flag!(:entitlement_events)
      create(:entitlement_value, organization:, entitlement: catalog_plan_entitlement, privilege: privilege, value: "10")
      contract_entitlement = create(:entitlement, :contract, organization:, contract: contract_123, feature: feature)
      create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: privilege, value: "15")
      contract_456
    end

    it "sends plan_entitlement.deleted and contract_entitlement.deleted with the renders before the delete" do
      expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with(
        "plan_entitlement.deleted", catalog_plan_entitlement, {values: [{privilege_code: "max", value: 10}], feature_code: "seats"}
      ).exactly(:once)

      expect(SendWebhookJob).to have_been_enqueued.with(
        "contract_entitlement.deleted", contract_123,
        {
          contract_entitlement: {
            lago_contract_id: contract_123.id, feature_code: "seats", source: "plan",
            values: [{privilege_code: "max", value: 15, plan_value: 10, source: "contract"}]
          }
        }
      ).once
      expect(SendWebhookJob).not_to have_been_enqueued.with("contract_entitlement.deleted", contract_456, anything)
    end
  end

  context "when feature does not exist" do
    let(:input) { {id: "non-existent-id"} }

    it "returns not found error for non-existent feature" do
      result = subject

      expect(result["errors"]).to be_present
    end
  end
end
