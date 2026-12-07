# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::PlanEntitlementsUpdateService do
  subject(:result) { described_class.call(organization:, plan:, entitlements_params:, partial: true) }

  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:plan) { create(:plan, organization:) }
  let(:feature) { create(:feature, organization:) }
  let(:privilege) { create(:privilege, feature:, code: "max", value_type: "integer") }
  let(:privilege2) { create(:privilege, feature:, code: "max_admins", value_type: "integer") }
  let(:entitlement) { create(:entitlement, plan:, feature:) }
  let(:entitlement_value) { create(:entitlement_value, entitlement:, privilege:, organization:, value: 10) }
  let(:entitlements_params) do
    {
      feature.code => {
        privilege.code => 60
      }
    }
  end

  before do
    privilege
    privilege2
    entitlement
    entitlement_value
  end

  describe "#call", :premium do
    it "returns success" do
      expect(result).to be_success
    end

    it "updates existing entitlement value" do
      expect { result }.to change { entitlement_value.reload.value }.from("10").to("60")
    end

    it "does not create new entitlement" do
      expect { result }.not_to change(Entitlement::Entitlement, :count)
    end

    it "does not create new entitlement value" do
      expect { result }.not_to change(Entitlement::EntitlementValue, :count)
    end

    it "returns entitlements in the result" do
      expect(result.entitlements).to include(entitlement)
    end

    it "sends `plan.updated` webhook" do
      expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)
    end

    it "produces an activity log" do
      subject
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
    end

    context "when privilege value does not exist" do
      let(:entitlements_params) do
        {
          feature.code => {
            privilege2.code => 30
          }
        }
      end

      it "creates new entitlement value" do
        expect { result }.to change(Entitlement::EntitlementValue, :count).by(1)
      end

      it "creates entitlement value with correct attributes" do
        ent_value = result.entitlements.find { it.entitlement_feature_id == feature.id }
          .values.find { it.entitlement_privilege_id == privilege2.id }

        expect(ent_value.value).to eq("30")
      end
    end

    context "when entitlement does not exist" do
      let(:new_feature) { create(:feature, organization:) }
      let(:new_privilege) { create(:privilege, organization:, feature: new_feature, code: "max_users", value_type: "integer") }
      let(:entitlements_params) do
        {
          new_feature.code => {
            new_privilege.code => 50
          }
        }
      end

      it "creates new entitlement" do
        expect { result }.to change(Entitlement::Entitlement, :count).by(1)
      end

      it "creates new entitlement value" do
        expect { result }.to change(Entitlement::EntitlementValue, :count).by(1)
      end

      it "creates entitlement with correct attributes" do
        ent_value = result.entitlements.find { it.entitlement_feature_id == new_feature.id }
          .values.find { it.entitlement_privilege_id == new_privilege.id }

        expect(ent_value.value).to eq("50")
        expect(ent_value.organization).to eq(organization)
        expect(ent_value.entitlement.plan).to eq(plan)
        expect(ent_value.entitlement.feature).to eq(new_feature)
        expect(ent_value.entitlement.organization).to eq(organization)
      end
    end

    context "when updating multiple features" do
      let(:feature2) { create(:feature, organization:) }
      let(:privilege3) { create(:privilege, organization:, feature: feature2, code: "max_storage", value_type: "integer") }
      let(:entitlement2) { create(:entitlement, organization:, plan:, feature: feature2) }
      let(:entitlement_value2) { create(:entitlement_value, entitlement: entitlement2, privilege: privilege3, organization:, value: "100") }
      let(:entitlements_params) do
        {
          feature.code => {
            privilege.code => 60
          },
          feature2.code => {
            privilege3.code => 200
          }
        }
      end

      before do
        entitlement2
        entitlement_value2
      end

      it "updates both entitlement values" do
        result
        expect(entitlement_value.reload.value).to eq("60")
        expect(entitlement_value2.reload.value).to eq("200")
      end

      it "returns both entitlements in the result" do
        expect(result.entitlements).to include(entitlement, entitlement2)
      end

      context "when the existing value of the second feature is set to null" do
        let(:entitlements_params) do
          {
            feature.code => {privilege.code => 60},
            feature2.code => {privilege3.code => nil}
          }
        end

        it "records the second feature and its privilege as the failing entry and writes nothing" do
          expect { result }.not_to change { entitlement_value.reload.value }

          expect(result.error.messages).to eq({"privilege.value": ["value_is_mandatory"]})
          expect(result.error.codes).to eq({"entitlements.#{feature2.code}.max_storage": ["value_is_mandatory"]})
          expect(result.failed_field).to be_nil
        end
      end
    end

    context "when plan is nil" do
      let(:result) { described_class.call(organization:, plan: nil, entitlements_params:, partial: true) }

      it "returns not found failure" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("plan_not_found")
      end
    end

    context "when plan is discarded" do
      let(:plan) { create(:plan, organization:, deleted_at: Time.current) }

      it "returns not found failure and writes nothing" do
        expect { result }.not_to change { entitlement_value.reload.value }

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("plan_not_found")
        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Utils::ActivityLog).not_to have_produced("plan.updated")
      end
    end

    context "when a concurrent request creates the same entitlement" do
      let(:new_feature) { create(:feature, organization:, code: "storage") }
      let(:new_privilege) { create(:privilege, organization:, feature: new_feature, code: "max_gb", value_type: "integer") }
      let(:entitlements_params) { {new_feature.code => {new_privilege.code => 100}} }

      before do
        # The concurrent request inserts its row after this one read the plan entitlements.
        allow(Entitlement::Entitlement).to receive(:create!).and_wrap_original do |original, **attributes|
          original.call(**attributes)
          original.call(**attributes)
        end
      end

      it "returns the validation error of a taken feature" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(feature: ["value_already_exist"])
        expect(plan.entitlements.where(feature: new_feature)).to be_empty
        expect(result.failed_field).to be_nil
        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Utils::ActivityLog).not_to have_produced("plan.updated")
      end
    end

    context "when a concurrent request creates the same entitlement value" do
      let(:entitlements_params) { {feature.code => {privilege2.code => 5}} }

      before do
        allow(Entitlement::EntitlementValue).to receive(:create!).and_wrap_original do |original, **attributes|
          original.call(**attributes)
          original.call(**attributes)
        end
      end

      it "returns the validation error of a taken privilege" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq(privilege: ["value_already_exist"])
        expect(Entitlement::EntitlementValue.where(privilege: privilege2)).to be_empty
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    context "with a catalog plan" do
      let(:plan) { create(:catalog_plan, organization:) }
      let(:entitlement) { create(:entitlement, :catalog_plan, catalog_plan: plan, feature:) }
      let(:new_feature) { create(:feature, organization:, code: "storage") }
      let(:new_privilege) { create(:privilege, organization:, feature: new_feature, code: "max_gb", value_type: "integer") }
      let(:entitlements_params) { {new_feature.code => {new_privilege.code => "100"}} }

      # The per-entitlement events of a catalog plan are behind the entitlement_events flag.
      before { organization.enable_feature_flag!(:entitlement_events) }

      context "without the entitlement_events flag" do
        before { organization.disable_feature_flag!(:entitlement_events) }

        it "logs nothing and sends no webhook" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end

      it "adds the feature and keeps the other ones" do
        expect(result).to be_success

        new_entitlement = plan.entitlements.find_by!(feature: new_feature)
        expect(new_entitlement.catalog_plan_id).to eq(plan.id)
        expect(new_entitlement.plan_id).to be_nil
        expect(new_entitlement.values.sole.value).to eq("100")
        expect(entitlement_value.reload.value).to eq("10")
        expect(result.entitlements).to eq([new_entitlement, entitlement])
      end

      it "logs and notifies only the added entitlement, with no plan.updated event" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

        new_entitlement = plan.entitlements.find_by!(feature: new_feature)
        expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.created", new_entitlement)
        expect(Utils::ActivityLog).to have_received(:produce).with(
          new_entitlement, "plan_entitlement.created", after_commit: true,
          changes: {"values" => [nil, [{privilege_code: "max_gb", value: 100}]]},
          activity_object: hash_including(lago_id: new_entitlement.id, values: [{privilege_code: "max_gb", value: 100}])
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).once
      end

      context "when a value is refused by the entitlement value" do
        let(:entitlements_params) { {feature.code => {privilege.code => nil}} }

        it "fails on the path of the privilege with the key of the privilege value and writes nothing" do
          expect { result }.not_to change { entitlement_value.reload.value }

          expect(result.error.messages).to eq({max_privilege_value: ["value_is_mandatory"]})
          expect(result.error.codes).to eq({"entitlements.#{feature.code}.max": ["value_is_mandatory"]})
        end
      end

      context "when a value of a kept entitlement changes" do
        let(:entitlements_params) { {feature.code => {privilege2.code => 5}} }

        it "logs and notifies the entitlement as updated with all its values" do
          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

          expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.updated", entitlement)
          expect(Utils::ActivityLog).to have_received(:produce).with(
            entitlement, "plan_entitlement.updated", after_commit: true,
            changes: {"values" => [[{privilege_code: "max", value: 10}], [{privilege_code: "max_admins", value: 5}, {privilege_code: "max", value: 10}]]},
            activity_object: hash_including(
              lago_id: entitlement.id,
              values: [{privilege_code: "max_admins", value: 5}, {privilege_code: "max", value: 10}]
            )
          ).once
        end
      end

      context "when a concurrent request creates the same entitlement" do
        before do
          # The concurrent request inserts its row after this one read the plan entitlements.
          allow(Entitlement::Entitlement).to receive(:create!).and_wrap_original do |original, **attributes|
            original.call(**attributes)
            original.call(**attributes)
          end
        end

        it "returns the validation error of a taken feature" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(feature: ["value_already_exist"])
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end

      context "when a concurrent request creates the same entitlement value" do
        let(:entitlements_params) { {feature.code => {privilege2.code => 5}} }

        before do
          allow(Entitlement::EntitlementValue).to receive(:create!).and_wrap_original do |original, **attributes|
            original.call(**attributes)
            original.call(**attributes)
          end
        end

        it "returns the validation error of a taken privilege" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(privilege: ["value_already_exist"])
          expect(entitlement.values.where(privilege: privilege2)).to be_empty
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end

      context "when the plan already holds more than 200 entitlements" do
        before do
          now = Time.current
          rows = bulk_create_features(organization, 200).values.map do
            {organization_id: organization.id, catalog_plan_id: plan.id, entitlement_feature_id: it, created_at: now, updated_at: now}
          end
          Entitlement::Entitlement.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
        end

        context "when the write updates an existing value" do
          let(:entitlements_params) { {feature.code => {privilege.code => 60}} }

          it "accepts it" do
            expect(result).to be_success
            expect(plan.entitlements.count).to eq(201) # 200 bulk + the entitlement of feature
            expect(entitlement_value.reload.value).to eq("60")
          end
        end

        context "when the write adds a feature" do
          it "refuses it and writes nothing" do
            expect { result }.not_to change(Entitlement::Entitlement.with_discarded, :count)

            expect(result).not_to be_success
            expect(result.error.messages).to eq(base: ["too_many_entitlements"])
            expect(result.error.meta).to eq(base: {max_items: 200})
            expect(result.failed_field).to be_nil
            expect(Utils::ActivityLog).not_to have_produced("plan.updated")
          end
        end
      end

      context "when the plan already holds 50 values on an entitlement" do
        # The value of privilege and 49 more: privilege2 has no value yet.
        let(:more_privileges) { create_list(:privilege, 49, organization:, feature:, value_type: "integer") }

        before do
          now = Time.current
          rows = more_privileges.map do |more_privilege|
            {organization_id: organization.id, entitlement_entitlement_id: entitlement.id,
             entitlement_privilege_id: more_privilege.id, value: "1", created_at: now, updated_at: now}
          end
          Entitlement::EntitlementValue.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
        end

        context "when the write updates an existing value" do
          let(:entitlements_params) { {feature.code => {privilege.code => 60}} }

          it "accepts it" do
            expect(result).to be_success
            expect(entitlement.values.count).to eq(50)
            expect(entitlement_value.reload.value).to eq("60")
          end
        end

        context "when the write adds one" do
          let(:entitlements_params) { {feature.code => {privilege2.code => 5}} }

          it "refuses it and writes nothing" do
            expect { result }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

            expect(result).not_to be_success
            expect(result.error.messages).to eq("entitlements.#{feature.code}": ["too_many_values"])
            expect(result.error.meta).to eq("entitlements.#{feature.code}": {max_items: 50})
            expect(result.failed_field).to be_nil
            expect(Utils::ActivityLog).not_to have_produced("plan.updated")
          end
        end
      end

      context "when replace_values is left at its default" do
        let(:entitlement_value2) { create(:entitlement_value, entitlement:, privilege: privilege2, organization:, value: 3) }

        before { entitlement_value2 }

        context "with an empty map for the feature" do
          let(:entitlements_params) { {feature.code => {}} }

          it "keeps the values of the feature and sends no event" do
            expect { result }.not_to have_enqueued_job(SendWebhookJob)

            expect(result).to be_success
            expect(entitlement.values.reload).to match_array([entitlement_value, entitlement_value2])
            expect(Utils::ActivityLog).not_to have_received(:produce)
          end
        end

        context "with a map that leaves out a privilege" do
          let(:entitlements_params) { {feature.code => {privilege.code => 60}} }

          it "merges: the privilege left out keeps its value" do
            expect(result).to be_success
            expect(entitlement_value.reload.value).to eq("60")
            expect(entitlement_value2.reload).not_to be_discarded
            expect(entitlement_value2.value).to eq("3")
          end
        end
      end

      context "with replace_values" do
        subject(:result) do
          described_class.call(organization:, plan:, entitlements_params:, partial: true, replace_values: true)
        end

        let(:entitlement_value) { create(:entitlement_value, entitlement:, privilege:, organization:, value: 50) }
        let(:entitlement_value2) { create(:entitlement_value, entitlement:, privilege: privilege2, organization:, value: 3) }
        let(:other_entitlement) { create(:entitlement, :catalog_plan, catalog_plan: plan, feature: new_feature) }
        let(:other_value) { create(:entitlement_value, entitlement: other_entitlement, privilege: new_privilege, organization:, value: 7) }
        let(:entitlements_params) { {feature.code => {privilege.code => 60}} }

        before do
          entitlement_value2
          other_value
        end

        it "updates the given value in place, discards the one left out and keeps the other features" do
          expect(result).to be_success

          expect(entitlement.values.reload.map { [it.id, it.value] }).to eq([[entitlement_value.id, "60"]])
          expect(entitlement_value2.reload).to be_discarded
          expect(other_value.reload).not_to be_discarded
          expect(other_value.value).to eq("7")
          expect(plan.entitlements.reload).to match_array([entitlement, other_entitlement])
        end

        it "logs and notifies the entitlement once as updated" do
          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

          expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.updated", entitlement)
          # Values are rendered newest privilege first: max_admins was created after max.
          expect(Utils::ActivityLog).to have_received(:produce).with(
            entitlement, "plan_entitlement.updated", after_commit: true,
            changes: {"values" => [[{privilege_code: "max_admins", value: 3}, {privilege_code: "max", value: 50}], [{privilege_code: "max", value: 60}]]},
            activity_object: hash_including(lago_id: entitlement.id, values: [{privilege_code: "max", value: 60}])
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).once
        end

        context "when the call repeats the stored state" do
          # The state the call above leaves: max is 60 and max_admins was discarded.
          let(:entitlement_value) { create(:entitlement_value, entitlement:, privilege:, organization:, value: 60) }
          let(:entitlement_value2) do
            create(:entitlement_value, entitlement:, privilege: privilege2, organization:, value: 3, deleted_at: Time.current)
          end

          it "changes nothing and sends no event" do
            expect { result }.not_to have_enqueued_job(SendWebhookJob)

            expect(result).to be_success
            expect(entitlement.values.reload.map { [it.id, it.value] }).to eq([[entitlement_value.id, "60"]])
            expect(Utils::ActivityLog).not_to have_received(:produce)
          end
        end

        context "with an empty map for the feature" do
          let(:entitlements_params) { {feature.code => {}} }

          it "keeps the entitlement with no values and notifies it as updated" do
            expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

            expect(result).to be_success
            expect(entitlement.reload).not_to be_discarded
            expect(entitlement.values.reload).to be_empty
            expect(other_value.reload).not_to be_discarded
            expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.updated", entitlement)
          end
        end

        context "with a feature the plan does not grant" do
          let(:added_feature) { create(:feature, organization:, code: "seats") }
          let(:added_privilege) { create(:privilege, organization:, feature: added_feature, code: "max", value_type: "integer") }
          let(:entitlements_params) { {added_feature.code => {added_privilege.code => 50}} }

          it "creates the entitlement with its values and notifies it as created" do
            expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times

            added = plan.entitlements.find_by!(feature: added_feature)
            expect(added.values.sole.value).to eq("50")
            expect(entitlement.values.reload).to match_array([entitlement_value, entitlement_value2])
            expect(SendWebhookJob).to have_been_enqueued.with("plan_entitlement.created", added)
          end
        end

        context "with more than 50 values for the feature" do
          # max and 50 more privileges: 51 values, one over the limit of 50.
          let(:more_privileges) { create_list(:privilege, 50, organization:, feature:, value_type: "integer") }
          let(:entitlements_params) do
            {feature.code => {privilege.code => 60}.merge(more_privileges.to_h { [it.code, 1] })}
          end

          it "refuses it and writes nothing" do
            expect { result }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

            expect(result).not_to be_success
            expect(result.error.messages).to eq("entitlements.#{feature.code}": ["too_many_values"])
            expect(result.error.meta).to eq("entitlements.#{feature.code}": {max_items: 50})
            expect(entitlement_value2.reload).not_to be_discarded
          end
        end
      end
    end

    context "when a feature value is null on a legacy plan" do
      let(:new_feature) { create(:feature, organization:, code: "storage") }
      let(:entitlements_params) { {new_feature.code => nil} }

      it "adds the entitlement with no values, as before" do
        expect(result).to be_success
        expect(plan.entitlements.find_by(feature: new_feature).values).to be_empty
      end
    end

    context "when another unique index refuses the write" do
      let(:new_feature) { create(:feature, organization:, code: "storage") }
      let(:entitlements_params) { {new_feature.code => {}} }

      before do
        allow(Entitlement::Entitlement).to receive(:create!) do
          create(:plan, organization:).update_column(:code, plan.code) # rubocop:disable Rails/SkipsModelValidations
        end
      end

      it "raises the error" do
        expect { result }.to raise_error(ActiveRecord::RecordNotUnique, /index_plans_on_organization_id_and_code/)
      end
    end

    context "when updating many features" do
      def feature_queries(count)
        features = create_list(:feature, count, organization:)
        privileges = features.map { create(:privilege, organization:, feature: it, code: "max", value_type: "integer") }
        params = features.zip(privileges).to_h { |f, p| [f.code, {p.code => 1}] }

        queries = 0
        counter = ->(*, payload) { queries += 1 if payload[:sql].include?(%("entitlement_features")) }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
          described_class.call(organization:, plan:, entitlements_params: params, partial: true)
        end
        queries
      end

      it "loads the features a fixed number of times" do
        expect(feature_queries(100)).to eq(feature_queries(2))
      end
    end

    context "when feature does not exist" do
      let(:entitlements_params) do
        {
          "nonexistent_feature" => {
            privilege.code => 60
          }
        }
      end

      it "returns not found failure" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("feature_not_found")
      end
    end

    context "when privilege does not exist" do
      let(:entitlements_params) do
        {
          feature.code => {
            "nonexistent_privilege" => 60
          }
        }
      end

      it "returns not found failure" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("privilege_not_found")
      end
    end

    context "when value is invalid for select privilege" do
      let(:select_privilege) { create(:privilege, organization:, feature:, code: "provider", value_type: "select", config: {"select_options" => ["okta", "ad"]}) }
      let(:entitlements_params) do
        {
          feature.code => {
            select_privilege.code => "invalid_option"
          }
        }
      end

      it "returns validation failure" do
        expect(result).not_to be_success
        expect(result.error.messages[:provider_privilege_value]).to eq ["value_not_in_select_options"]
      end
    end

    context "when entitlements_params is empty" do
      let(:entitlements_params) { {} }

      it "returns success" do
        expect(result).to be_success
      end

      it "does not change any entitlement values" do
        expect { result }.not_to change { entitlement_value.reload.value }
      end
    end

    context "with bullet gem to detect N+1 queries", bullet: {unused_eager_loading: false} do
      context "when updating multiple features with multiple privileges" do
        let(:feature) { create(:feature, organization:) }
        let(:feature2) { create(:feature, organization:, code: "storage") }
        let(:feature3) { create(:feature, organization:, code: "api") }
        let(:privilege) { create(:privilege, feature:, code: "max", value_type: "integer") }
        let(:privilege2) { create(:privilege, feature:, code: "max_admins", value_type: "integer") }
        let(:privilege3) { create(:privilege, organization:, feature: feature2, code: "max_storage", value_type: "integer") }
        let(:privilege4) { create(:privilege, organization:, feature: feature2, code: "max_bandwidth", value_type: "integer") }
        let(:privilege5) { create(:privilege, organization:, feature: feature3, code: "max_requests", value_type: "integer") }
        let(:privilege6) { create(:privilege, organization:, feature: feature3, code: "max_rate_limit", value_type: "integer") }
        let(:entitlement2) { create(:entitlement, organization:, plan:, feature: feature2) }
        let(:entitlement3) { create(:entitlement, organization:, plan:, feature: feature3) }
        let(:entitlement_value2) { create(:entitlement_value, entitlement: entitlement2, privilege: privilege3, organization:, value: "100") }
        let(:entitlement_value3) { create(:entitlement_value, entitlement: entitlement3, privilege: privilege5, organization:, value: "1000") }
        let(:entitlements_params) do
          {
            feature.code => {
              privilege.code => 60,
              privilege2.code => 5
            },
            feature2.code => {
              privilege3.code => 200,
              privilege4.code => 50
            },
            feature3.code => {
              privilege5.code => 2000,
              privilege6.code => 100
            }
          }
        end

        before do
          feature2
          feature3
          privilege3
          privilege4
          privilege5
          privilege6
          entitlement2
          entitlement3
          entitlement_value2
          entitlement_value3

          # NOTE: SendWebhookJob.perform_later checks organization.webhook_endpoints,
          #       which Bullet flags as an N+1. It is not part of this test.
          Bullet.add_safelist(type: :n_plus_one_query, class_name: "Organization", association: :webhook_endpoints)
        end

        after do
          Bullet.delete_safelist(type: :n_plus_one_query, class_name: "Organization", association: :webhook_endpoints)
        end

        it "does not trigger N+1 queries when updating multiple features and privileges" do
          result

          expect(result).to be_success
          expect(result.entitlements.count).to eq(3)
        end
      end
    end
  end
end
