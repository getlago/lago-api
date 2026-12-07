# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Entitlement::RemoveCatalogPlanEntitlement do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let(:required_permission) { "plans:update" }
  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog] }
  let(:membership) { create(:membership, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:feature) { create(:feature, organization:, code: "seats") }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max", value_type: "integer") }
  let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }
  let(:entitlement_value) { create(:entitlement_value, organization:, entitlement:, privilege:, value: "50") }
  let(:other_feature) { create(:feature, organization:, code: "sso") }
  let(:other_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: other_feature) }
  let(:feature_code) { "seats" }

  let(:input) { {catalogPlanId: catalog_plan.id, featureCode: feature_code} }

  let(:mutation) do
    <<~GQL
      mutation($input: RemoveCatalogPlanEntitlementInput!) {
        removeCatalogPlanEntitlement(input: $input) {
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

  before do
    entitlement_value
    other_entitlement
    allow(Utils::ActivityLog).to receive(:produce).and_call_original
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "discards the entitlement and its values, keeps the other entitlements and sends no event" do
    expect { execution }.not_to have_enqueued_job(SendWebhookJob)

    expect(execution["data"]["removeCatalogPlanEntitlement"]).to eq("featureCode" => "seats")
    expect(entitlement.reload).to be_discarded
    expect(entitlement_value.reload).to be_discarded
    expect(other_entitlement.reload).not_to be_discarded
    expect(catalog_plan.entitlements.reload).to eq([other_entitlement])
    expect(Utils::ActivityLog).not_to have_received(:produce)
  end

  context "with the entitlement_events flag" do
    let(:feature_flags) { %w[product_catalog entitlement_events] }

    it "sends one plan_entitlement.deleted webhook after commit, with the values it held" do
      expect { execution }.to have_enqueued_job_after_commit(SendWebhookJob)
        .with("plan_entitlement.deleted", entitlement, {values: [{privilege_code: "max", value: 50}]})

      expect(sent_webhooks).to eq(["plan_entitlement.deleted"])
    end

    it "produces one plan_entitlement.deleted activity log" do
      execution

      values = [{privilege_code: "max", value: 50}]
      deleted = Entitlement::Entitlement.with_discarded.find(entitlement.id)
      expect(Utils::ActivityLog).to have_received(:produce).with(
        entitlement, "plan_entitlement.deleted", after_commit: true,
        changes: {"values" => [values, nil]},
        activity_object: {
          lago_id: entitlement.id,
          plan_code: catalog_plan.code,
          feature_code: "seats",
          values:,
          created_at: deleted.created_at.iso8601,
          updated_at: deleted.updated_at.iso8601,
          deleted_at: deleted.deleted_at.iso8601
        }
      ).once
      expect(Utils::ActivityLog).to have_received(:produce).once
    end
  end

  context "when the plan does not grant the feature" do
    let(:feature_code) { "sso" }
    let(:other_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: other_feature) }

    it "returns a not found error on the feature and discards nothing" do
      expect_not_found(execution, details: {feature: ["not_found"]})
      expect(other_entitlement.reload).not_to be_discarded
      expect(entitlement.reload).not_to be_discarded
    end
  end

  context "when a concurrent request removes the entitlement after it was looked up" do
    let(:feature_flags) { %w[product_catalog entitlement_events] }

    before do
      allow(Entitlement::PlanEntitlementDestroyService).to receive(:call).and_wrap_original do |original, entitlement:|
        Entitlement::Entitlement.find(entitlement.id).discard!
        original.call(entitlement:)
      end
    end

    it "returns a not found error on the feature and sends no event" do
      expect { execution }.not_to have_enqueued_job(SendWebhookJob)

      expect_not_found(execution, details: {feature: ["not_found"]})
    end
  end

  context "when the feature code is unknown" do
    let(:feature_code) { "unknown" }

    it "returns a not found error on the feature" do
      expect_not_found(execution, details: {feature: ["not_found"]})
    end
  end

  context "when the feature is discarded" do
    let(:feature_flags) { %w[product_catalog entitlement_events] }

    before { feature.discard! }

    it "returns a not found error on the feature, discards nothing and sends no event" do
      expect { execution }.not_to have_enqueued_job(SendWebhookJob)

      expect_not_found(execution, details: {feature: ["not_found"]})
      expect(Entitlement::Entitlement.find(entitlement.id)).not_to be_discarded
    end
  end

  context "when the catalog plan does not exist" do
    let(:input) { {catalogPlanId: SecureRandom.uuid, featureCode: feature_code} }

    it "returns a not found error on the plan" do
      expect_not_found(execution, details: {plan: ["not_found"]})
    end
  end

  context "when the catalog plan is discarded" do
    before { catalog_plan.discard! }

    it "returns a not found error on the plan and discards nothing" do
      expect_not_found(execution, details: {plan: ["not_found"]})
      expect(entitlement.reload).not_to be_discarded
    end
  end

  context "when the catalog plan belongs to another organization" do
    let(:other_organization) { create(:organization, feature_flags:) }
    let(:catalog_plan) { create(:catalog_plan, organization: other_organization) }
    let(:feature) { create(:feature, organization: other_organization, code: "seats") }
    let(:privilege) { create(:privilege, organization: other_organization, feature:, code: "max", value_type: "integer") }
    let(:entitlement) { create(:entitlement, :catalog_plan, organization: other_organization, catalog_plan:, feature:) }
    let(:entitlement_value) { create(:entitlement_value, organization: other_organization, entitlement:, privilege:, value: "50") }
    let(:other_entitlement) { nil }

    it "returns a not found error on the plan and discards nothing" do
      expect_not_found(execution, details: {plan: ["not_found"]})
      expect(entitlement.reload).not_to be_discarded
    end
  end

  context "when the organization is not on the product catalog", product_catalog: false do
    let(:feature_flags) { [] }

    it "returns a feature unavailable error and discards nothing" do
      expect(execution["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
      expect(entitlement.reload).not_to be_discarded
    end
  end
end
