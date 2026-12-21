# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Entitlement::CreateOrUpdateCatalogPlanEntitlement do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let_it_be(:organization) { create(:organization, feature_flags: %w[product_catalog]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:feature) { create(:feature, organization:, code: "seats", name: "Seats") }
  let_it_be(:privilege) { create(:privilege, organization:, feature:, code: "max", value_type: "integer", created_at: 2.days.ago) }
  let_it_be(:privilege2) { create(:privilege, organization:, feature:, code: "max_admins", value_type: "integer", created_at: 1.day.ago) }
  let_it_be(:other_feature) { create(:feature, organization:, code: "sso") }
  let_it_be(:other_privilege) { create(:privilege, organization:, feature: other_feature, code: "provider", value_type: "string") }

  let(:required_permission) { "plans:update" }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:select_privilege) do
    create(:privilege, organization:, feature:, code: "reset", value_type: "select", config: {select_options: %w[email slack]})
  end
  let(:other_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: other_feature) }
  let(:other_value) { create(:entitlement_value, organization:, entitlement: other_entitlement, privilege: other_privilege, value: "okta") }
  let(:privileges) { [{privilegeCode: "max", value: "50"}, {privilegeCode: "max_admins", value: "3"}] }
  let(:entitlement_input) { {featureCode: "seats", privileges:} }

  let(:input) { {catalogPlanId: catalog_plan.id, entitlement: entitlement_input} }

  let(:mutation) do
    <<~GQL
      mutation($input: CreateOrUpdateCatalogPlanEntitlementInput!) {
        createOrUpdateCatalogPlanEntitlement(input: $input) {
          code
          name
          privileges { code value valueType }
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
    other_value
    allow(Utils::ActivityLog).to receive(:produce).and_call_original
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  context "when the plan does not grant the feature" do
    it "grants it with its values and keeps the other entitlements" do
      # Newest privilege first: max_admins was created after max.
      expect(execution["data"]["createOrUpdateCatalogPlanEntitlement"]).to eq(
        "code" => "seats",
        "name" => "Seats",
        "privileges" => [
          {"code" => "max_admins", "value" => "3", "valueType" => "integer"},
          {"code" => "max", "value" => "50", "valueType" => "integer"}
        ]
      )
      entitlement = catalog_plan.entitlements.find_by!(feature:)
      expect(entitlement.values.map { [it.privilege.code, it.value] }).to match_array([%w[max 50], %w[max_admins 3]])
      expect(other_entitlement.reload).not_to be_discarded
      expect(other_value.reload.value).to eq("okta")
    end

    it "sends one plan_entitlement.created webhook and activity log, and no plan.updated" do
      expect { execution }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

      entitlement = catalog_plan.entitlements.find_by!(feature:)
      expect(sent_webhooks).to eq(["plan_entitlement.created"])
      expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.created", entitlement)
      values = [{privilege_code: "max_admins", value: 3}, {privilege_code: "max", value: 50}]
      expect(Utils::ActivityLog).to have_received(:produce).with(
        entitlement, "plan_entitlement.created", after_commit: true,
        changes: {"values" => [nil, values]},
        activity_object: hash_including(lago_id: entitlement.id, feature_code: "seats", values:)
      ).once
      expect(Utils::ActivityLog).to have_received(:produce).once
    end
  end

  context "when the plan already grants the feature" do
    let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }
    let(:max_value) { create(:entitlement_value, organization:, entitlement:, privilege:, value: "50") }
    let(:max_admins_value) { create(:entitlement_value, organization:, entitlement:, privilege: privilege2, value: "3") }
    let(:privileges) { [{privilegeCode: "max", value: "60"}] }

    before do
      max_value
      max_admins_value
    end

    it "replaces its values, discarding the privileges left out, and sends one plan_entitlement.updated" do
      expect { execution }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

      expect(execution["data"]["createOrUpdateCatalogPlanEntitlement"]).to eq(
        "code" => "seats",
        "name" => "Seats",
        "privileges" => [{"code" => "max", "value" => "60", "valueType" => "integer"}]
      )
      expect(max_value.reload.value).to eq("60")
      expect(max_admins_value.reload).to be_discarded
      expect(entitlement.reload).not_to be_discarded
      expect(sent_webhooks).to eq(["plan_entitlement.updated"])
      expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.updated", entitlement)
      expect(other_value.reload.value).to eq("okta")
    end

    context "when the call repeats the stored values" do
      let(:privileges) { [{privilegeCode: "max", value: "50"}, {privilegeCode: "max_admins", value: "3"}] }

      it "returns the same entitlement and sends no event" do
        expect { execution }.not_to have_enqueued_job(SendWebhookJob)

        expect(execution["data"]["createOrUpdateCatalogPlanEntitlement"]["privileges"]).to eq([
          {"code" => "max_admins", "value" => "3", "valueType" => "integer"},
          {"code" => "max", "value" => "50", "valueType" => "integer"}
        ])
        expect(catalog_plan.entitlements.where(feature:)).to eq([entitlement])
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "with an empty privilege list" do
      let(:privileges) { [] }

      it "keeps the entitlement with no values" do
        expect(execution["data"]["createOrUpdateCatalogPlanEntitlement"]).to eq(
          "code" => "seats", "name" => "Seats", "privileges" => []
        )
        expect(entitlement.reload).not_to be_discarded
        expect(max_value.reload).to be_discarded
        expect(max_admins_value.reload).to be_discarded
        expect(sent_webhooks).to eq(["plan_entitlement.updated"])
      end
    end

    context "without privileges" do
      let(:entitlement_input) { {featureCode: "seats"} }

      it "keeps the entitlement with no values" do
        expect(execution["data"]["createOrUpdateCatalogPlanEntitlement"]).to eq(
          "code" => "seats", "name" => "Seats", "privileges" => []
        )
        expect(entitlement.reload).not_to be_discarded
        expect(max_value.reload).to be_discarded
        expect(max_admins_value.reload).to be_discarded
      end
    end

    context "when the plan grants another feature created after it" do
      let(:other_entitlement) do
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: other_feature, created_at: 1.minute.from_now)
      end

      it "returns the entitlement of the given feature" do
        expect(execution["data"]["createOrUpdateCatalogPlanEntitlement"]["code"]).to eq("seats")
      end
    end
  end

  context "when the catalog plan does not exist" do
    let(:input) { {catalogPlanId: SecureRandom.uuid, entitlement: entitlement_input} }

    it "returns a not found error on the plan" do
      expect_not_found(execution, details: {plan: ["not_found"]})
    end
  end

  context "when the catalog plan is discarded" do
    before { catalog_plan.discard! }

    it "returns a not found error on the plan and writes nothing" do
      expect_not_found(execution, details: {plan: ["not_found"]})
      expect(Entitlement::Entitlement.where(feature:)).to be_empty
    end
  end

  context "when the catalog plan belongs to another organization" do
    let(:catalog_plan) { create(:catalog_plan, organization: create(:organization)) }

    it "returns a not found error on the plan and writes nothing" do
      expect_not_found(execution, details: {plan: ["not_found"]})
      expect(Entitlement::Entitlement.where(feature:)).to be_empty
    end
  end

  context "when the feature does not exist" do
    let(:entitlement_input) { {featureCode: "unknown", privileges:} }

    it "returns a not found error on the feature" do
      expect_not_found(execution, details: {feature: ["not_found"]})
    end
  end

  context "when a privilege does not exist" do
    let(:privileges) { [{privilegeCode: "unknown", value: "1"}] }

    it "returns a not found error on the privilege and writes nothing" do
      expect_not_found(execution, details: {privilege: ["not_found"]})
      expect(catalog_plan.entitlements.where(feature:)).to be_empty
    end
  end

  context "when an integer value is invalid" do
    let(:privileges) { [{privilegeCode: "max", value: "many"}] }

    it "returns value_is_invalid on the privilege value" do
      expect_unprocessable_entity(execution, details: {maxPrivilegeValue: ["value_is_invalid"]})
    end
  end

  context "when a select value is not an option" do
    let(:privileges) { [{privilegeCode: "reset", value: "sms"}] }

    before { select_privilege }

    it "returns value_not_in_select_options on the privilege value" do
      expect_unprocessable_entity(execution, details: {resetPrivilegeValue: ["value_not_in_select_options"]})
    end
  end

  context "when a string value is empty" do
    let(:privileges) { [{privilegeCode: "label", value: ""}] }

    before { create(:privilege, organization:, feature:, code: "label", value_type: "string") }

    it "returns value_is_mandatory on the privilege value and writes nothing" do
      expect_unprocessable_entity(execution, details: {labelPrivilegeValue: ["value_is_mandatory"]})
      expect(catalog_plan.entitlements.where(feature:)).to be_empty
    end
  end

  context "when a privilege code is repeated" do
    let(:privileges) { [{privilegeCode: "max", value: "1"}, {privilegeCode: "max_admins", value: "3"}, {privilegeCode: "max", value: "2"}] }

    it "returns value_already_exist on the repeated privilege and writes nothing" do
      expect_unprocessable_entity(execution, details: {"privileges[2].privilegeCode": ["value_already_exist"]})
      expect(catalog_plan.entitlements.where(feature:)).to be_empty
    end
  end

  context "when the plan already holds 200 entitlements" do
    before do
      now = Time.current
      rows = bulk_create_features(organization, 199).values.map do
        {organization_id: organization.id, catalog_plan_id: catalog_plan.id, entitlement_feature_id: it, created_at: now, updated_at: now}
      end
      Entitlement::Entitlement.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
    end

    it "refuses the 201st with too_many_entitlements and writes nothing" do
      expect(catalog_plan.entitlements.count).to eq(200) # 199 bulk + sso
      expect_unprocessable_entity(execution, details: {base: ["too_many_entitlements"]})
      expect(catalog_plan.entitlements.count).to eq(200)
    end
  end

  context "when the input holds 51 values" do
    let(:more_privileges) { create_list(:privilege, 48, organization:, feature:, value_type: "integer") }
    let(:privileges) do
      [privilege, privilege2, *more_privileges].map { {privilegeCode: it.code, value: "1"} }
        .push({privilegeCode: select_privilege.code, value: "email"})
    end

    it "refuses it with too_many_values on the feature and writes nothing" do
      expect(privileges.size).to eq(51) # max + max_admins + 48 more + reset
      expect_unprocessable_entity(execution, details: {privileges: ["too_many_values"]})
      expect(catalog_plan.entitlements.where(feature:)).to be_empty
    end
  end

  context "when the organization is not on the product catalog", product_catalog: false do
    let(:organization) { create(:organization, feature_flags: []) }
    let(:membership) { create(:membership, organization:) }
    let(:feature) { create(:feature, organization:, code: "seats", name: "Seats") }
    let(:other_value) { nil }

    before do
      create(:privilege, organization:, feature:, code: "max", value_type: "integer")
      create(:privilege, organization:, feature:, code: "max_admins", value_type: "integer")
    end

    it "returns a feature unavailable error and writes nothing" do
      expect(execution["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
      expect(catalog_plan.entitlements.where(feature:)).to be_empty
    end
  end
end
