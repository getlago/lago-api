# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::PlanEntitlementGrantService do
  subject(:result) { described_class.call(plan:, feature_code:, values:) }

  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:catalog_plan, refind: true) { create(:catalog_plan, organization:) }
  let_it_be(:seats) { create(:feature, organization:, code: "seats") }
  let_it_be(:max_privilege) { create(:privilege, :integer_type, organization:, feature: seats, code: "max") }
  let_it_be(:sso) { create(:feature, organization:, code: "sso") }
  let_it_be(:provider_privilege) { create(:privilege, :string_type, organization:, feature: sso, code: "provider") }
  let_it_be(:tier_privilege) { create(:privilege, :select_type, organization:, feature: sso, code: "tier") }
  let_it_be(:seats_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }
  let_it_be(:seats_value) { create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: max_privilege, value: "10") }

  let(:plan) { catalog_plan }
  let(:feature_code) { "sso" }
  let(:values) { [{"privilege_code" => "provider", "value" => "okta"}] }

  before { allow(Utils::ActivityLog).to receive(:produce).and_call_original }

  def granted_values(feature)
    Entitlement::EntitlementValue
      .joins(:entitlement, :privilege)
      .where(entitlement_entitlements: {catalog_plan_id: catalog_plan.id, entitlement_feature_id: feature.id})
      .pluck("entitlement_privileges.code", :value)
  end

  shared_examples "writes nothing" do
    it "writes no entitlement and no value" do
      expect { result }
        .to not_change(Entitlement::Entitlement, :count)
        .and not_change(Entitlement::EntitlementValue, :count)
    end
  end

  describe "#call", :premium do
    it "grants the feature with its values and keeps the other features" do
      expect { result }
        .to change(Entitlement::Entitlement, :count).by(1)
        .and change(Entitlement::EntitlementValue, :count).by(1)

      expect(result).to be_success
      expect(result.entitlement).to have_attributes(catalog_plan_id: catalog_plan.id, entitlement_feature_id: sso.id)
      expect(result.entitlement.feature.code).to eq("sso")
      expect(result.entitlement.values.map { [it.privilege.code, it.value] }).to eq([["provider", "okta"]])
      expect(granted_values(sso)).to eq([["provider", "okta"]])
      expect(granted_values(seats)).to eq([["max", "10"]])
      expect(seats_entitlement.reload.deleted_at).to be_nil
    end

    context "with symbol keys" do
      let(:values) { [{privilege_code: "provider", value: "okta"}] }

      it "grants the feature with its values" do
        expect(result).to be_success
        expect(granted_values(sso)).to eq([["provider", "okta"]])
      end
    end

    context "with nil values" do
      let(:values) { nil }

      it "grants the feature with no values" do
        expect { result }.to change(Entitlement::Entitlement, :count).by(1)

        expect(result).to be_success
        expect(result.entitlement.feature.code).to eq("sso")
        expect(result.entitlement.values).to be_empty
        expect(granted_values(sso)).to eq([])
      end
    end

    context "with empty values" do
      let(:values) { [] }

      it "grants the feature with no values" do
        expect { result }.to change(Entitlement::Entitlement, :count).by(1)

        expect(result).to be_success
        expect(result.entitlement.values).to be_empty
      end
    end

    context "with an integer sent as a string" do
      let(:feature_code) { "storage" }
      let(:values) { [{"privilege_code" => "quota", "value" => "10"}] }

      before do
        storage = create(:feature, organization:, code: "storage")
        create(:privilege, :integer_type, organization:, feature: storage, code: "quota")
      end

      it "stores the value" do
        expect(result).to be_success
        expect(result.entitlement.values.map { [it.privilege.code, it.value] }).to eq([["quota", "10"]])
      end
    end

    context "with numeric codes" do
      let(:feature_code) { 123 }
      let(:values) { [{"privilege_code" => 5, "value" => "10"}] }

      before do
        numbered = create(:feature, organization:, code: "123")
        create(:privilege, :integer_type, organization:, feature: numbered, code: "5")
      end

      it "grants the feature of the same string code" do
        expect(result).to be_success
        expect(result.entitlement.feature.code).to eq("123")
        expect(result.entitlement.values.map { [it.privilege.code, it.value] }).to eq([["5", "10"]])
      end

      context "with the same privilege code as a number and a string" do
        let(:values) { [{"privilege_code" => 5, "value" => "10"}, {"privilege_code" => "5", "value" => "20"}] }

        include_examples "writes nothing"

        it "returns value_already_exist on the repeat" do
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq({"values[1].privilege_code": ["value_already_exist"]})
        end
      end
    end

    context "when the feature is already granted" do
      let(:feature_code) { "seats" }
      let(:values) { [{"privilege_code" => "max", "value" => 20}] }

      include_examples "writes nothing"

      it "returns value_already_exist on feature_code and keeps the value" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(feature_code: ["value_already_exist"])
        expect(seats_value.reload.value).to eq("10")
      end
    end

    context "when the entitlement of the feature was discarded" do
      let(:feature_code) { "seats" }
      let(:values) { [{"privilege_code" => "max", "value" => 20}] }

      before { Entitlement::Entitlement.find(seats_entitlement.id).discard! }

      it "grants the feature again" do
        expect { result }.to change(Entitlement::Entitlement, :count).by(1)

        expect(result).to be_success
        expect(result.entitlement.id).not_to eq(seats_entitlement.id)
        expect(result.entitlement.values.map { [it.privilege.code, it.value] }).to eq([["max", "20"]])
      end
    end

    context "with a blank feature_code" do
      let(:feature_code) { "" }

      include_examples "writes nothing"

      it "returns value_is_mandatory on feature_code" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(feature_code: ["value_is_mandatory"])
      end
    end

    context "with a nil feature_code and an invalid item" do
      let(:feature_code) { nil }
      let(:values) { [{"value" => "okta"}] }

      it "returns value_is_mandatory on feature_code only" do
        expect(result.error.codes).to eq(feature_code: ["value_is_mandatory"])
      end
    end

    context "with an item without privilege_code" do
      let(:values) { [{"privilege_code" => "provider", "value" => "okta"}, {"value" => "gold"}] }

      include_examples "writes nothing"

      it "returns value_is_mandatory on its privilege_code" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq("values[1].privilege_code": ["value_is_mandatory"])
      end
    end

    context "with an item with a blank privilege_code" do
      let(:values) { [{"privilege_code" => " ", "value" => "okta"}] }

      it "returns value_is_mandatory on its privilege_code" do
        expect(result.error.codes).to eq("values[0].privilege_code": ["value_is_mandatory"])
      end
    end

    context "with an item without value" do
      let(:values) { [{"privilege_code" => "provider"}] }

      include_examples "writes nothing"

      it "returns value_is_mandatory on its value" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq("values[0].value": ["value_is_mandatory"])
      end
    end

    context "with an item with a nil value" do
      let(:values) { [{"privilege_code" => "provider", "value" => "okta"}, {privilege_code: "tier", value: nil}] }

      it "returns value_is_mandatory on its value" do
        expect(result.error.codes).to eq("values[1].value": ["value_is_mandatory"])
      end
    end

    context "with an item with a false value" do
      let(:values) { [{privilege_code: "provider", value: false}] }

      it "leaves the value to the merge, which refuses it on its value" do
        expect(result.error.codes).to eq("values[0].value": ["value_is_invalid"])
      end
    end

    context "with an item with an empty string value" do
      let(:values) { [{"privilege_code" => "provider", "value" => ""}] }

      include_examples "writes nothing"

      it "returns value_is_mandatory on its value from the merge" do
        expect(result.error.codes).to eq("values[0].value": ["value_is_mandatory"])
      end
    end

    context "with a repeated privilege_code" do
      let(:values) { [{"privilege_code" => "provider", "value" => "okta"}, {"privilege_code" => "provider", "value" => "google"}] }

      include_examples "writes nothing"

      it "returns value_already_exist on the second occurrence" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq("values[1].privilege_code": ["value_already_exist"])
      end
    end

    context "with a repeated privilege_code and a later item without value" do
      let(:values) do
        [{"privilege_code" => "provider", "value" => "okta"}, {"privilege_code" => "provider", "value" => "google"}, {"privilege_code" => "tier"}]
      end

      it "reports the missing value first" do
        expect(result.error.codes).to eq("values[2].value": ["value_is_mandatory"])
      end
    end

    context "with an unknown feature" do
      let(:feature_code) { "unknown" }
      let(:values) { [] }

      include_examples "writes nothing"

      it "returns a not found feature failure" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "with a discarded feature" do
      before { Entitlement::Feature.find(sso.id).discard! }

      include_examples "writes nothing"

      it "returns a not found feature failure" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "with an unknown privilege" do
      let(:values) { [{"privilege_code" => "unknown", "value" => "okta"}] }

      include_examples "writes nothing"

      it "returns a not found privilege failure" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("privilege")
      end
    end

    context "with an invalid integer" do
      let(:feature_code) { "storage" }
      let(:values) { [{"privilege_code" => "quota", "value" => "abc"}] }

      before do
        storage = create(:feature, organization:, code: "storage")
        create(:privilege, :integer_type, organization:, feature: storage, code: "quota")
      end

      include_examples "writes nothing"

      it "returns value_is_invalid on its value" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq("values[0].value": ["value_is_invalid"])
        expect(result.error.meta).to eq({})
      end
    end

    context "with a select value outside the options" do
      let(:values) { [{"privilege_code" => "provider", "value" => "okta"}, {"privilege_code" => "tier", "value" => "option9"}] }

      include_examples "writes nothing"

      it "returns value_not_in_select_options on its value with the allowed values" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq("values[1].value": ["value_not_in_select_options"])
        expect(result.error.meta).to eq("values[1].value": {allowed_values: ["option1", "option2", "option3"]})
      end
    end

    context "with more values than the limit" do
      let(:feature_code) { "storage" }
      # One value per privilege: 51 privileges, one over MAX_ENTITLEMENT_VALUES.
      let(:values) { Array.new(51) { {"privilege_code" => "p_#{it}", "value" => "x"} } }

      before do
        storage = create(:feature, organization:, code: "storage")
        now = Time.current
        rows = Array.new(51) do
          {organization_id: organization.id, entitlement_feature_id: storage.id, code: "p_#{it}", value_type: "string", config: {}, created_at: now, updated_at: now}
        end
        Entitlement::Privilege.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
      end

      include_examples "writes nothing"

      it "returns too_many_values on values" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(values: ["too_many_values"])
        expect(result.error.meta).to eq(values: {max_items: 50})
      end
    end

    context "when the plan already has the maximum number of entitlements" do
      let(:values) { [] }

      before do
        # seats and 199 bulk features: 200 entitlements, the limit.
        now = Time.current
        rows = bulk_create_features(organization, 199).values.map do |feature_id|
          {organization_id: organization.id, catalog_plan_id: catalog_plan.id, entitlement_feature_id: feature_id, created_at: now, updated_at: now}
        end
        Entitlement::Entitlement.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
      end

      include_examples "writes nothing"

      it "returns too_many_entitlements on base" do
        expect(catalog_plan.entitlements.count).to eq(200)
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(base: ["too_many_entitlements"])
        expect(result.error.meta).to eq(base: {max_items: 200})
      end
    end

    context "when the insert hits the entitlement unique index" do
      before do
        # A concurrent grant inserts the same entitlement after this one read the plan entitlements.
        allow(Entitlement::Entitlement).to receive(:create!).and_wrap_original do |original, **attributes|
          original.call(**attributes)
          original.call(**attributes)
        end
      end

      include_examples "writes nothing"

      it "returns value_already_exist on feature_code" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(feature_code: ["value_already_exist"])
      end
    end

    context "when the plan is nil" do
      let(:plan) { nil }

      it "returns a not found plan failure" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("plan")
      end
    end

    context "when the plan is discarded" do
      before { catalog_plan.discard! }

      include_examples "writes nothing"

      it "returns a not found plan failure" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("plan")
      end
    end

    context "with the entitlement_events flag and a webhook endpoint" do
      before do
        organization.enable_feature_flag!(:entitlement_events)
        create(:webhook_endpoint, organization:)
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      end

      it "sends one `plan_entitlement.created` webhook and one activity log" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(:once)

        expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.created", result.entitlement)
        expect(Utils::ActivityLog).to have_received(:produce).with(
          result.entitlement, "plan_entitlement.created", after_commit: true,
          changes: {"values" => [nil, [{privilege_code: "provider", value: "okta"}]]},
          activity_object: hash_including(lago_id: result.entitlement.id)
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).once
      end

      context "when the feature is already granted" do
        let(:feature_code) { "seats" }
        let(:values) { [{"privilege_code" => "max", "value" => 20}] }

        it "sends nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result).not_to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end

      context "when the value is invalid" do
        let(:values) { [{"privilege_code" => "tier", "value" => "option9"}] }

        it "sends nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result).not_to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end
    end

    context "without the entitlement_events flag" do
      before do
        create(:webhook_endpoint, organization:)
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      end

      it "grants the feature, logs nothing and sends no webhook" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect(result).to be_success
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end
  end
end
