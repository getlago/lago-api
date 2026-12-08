# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::PlanEntitlementValueUpdateService do
  subject(:result) { described_class.call(plan:, feature_code:, privilege_code:, value:) }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:plan) { catalog_plan }
  let(:feature) { create(:feature, organization:, code: "seats") }
  let(:integer_privilege) { create(:privilege, :integer_type, organization:, feature:, code: "max") }
  let(:boolean_privilege) { create(:privilege, :boolean_type, organization:, feature:, code: "sso") }
  let(:string_privilege) { create(:privilege, :string_type, organization:, feature:, code: "label") }
  let(:select_privilege) { create(:privilege, :select_type, organization:, feature:, code: "tier") }
  let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }
  let(:feature_code) { "seats" }
  let(:privilege_code) { "max" }
  let(:value) { 60 }

  before do
    integer_privilege
    boolean_privilege
    string_privilege
    select_privilege
    entitlement
    allow(Utils::ActivityLog).to receive(:produce).and_call_original
  end

  def stored_value(privilege)
    Entitlement::EntitlementValue.where(entitlement:, privilege:).pick(:value)
  end

  describe "#call", :premium do
    it "creates the missing value and returns the reloaded entitlement" do
      expect { result }.to change(Entitlement::EntitlementValue, :count).by(1)

      expect(result).to be_success
      expect(stored_value(integer_privilege)).to eq("60")
      expect(result.entitlement).to eq(entitlement)
      expect(result.entitlement.association(:feature)).to be_loaded
      expect(result.entitlement.association(:catalog_plan)).to be_loaded
      expect(result.entitlement.values).to be_loaded
      expect(result.entitlement.values.map { [it.privilege.code, it.value] }).to eq([["max", "60"]])
    end

    context "with an integer sent as a string" do
      let(:value) { "60" }

      it "stores the value" do
        expect(result).to be_success
        expect(stored_value(integer_privilege)).to eq("60")
      end
    end

    context "with a boolean false" do
      let(:privilege_code) { "sso" }
      let(:value) { false }

      it "stores it as a word" do
        expect(result).to be_success
        expect(stored_value(boolean_privilege)).to eq("false")
      end
    end

    context "with a select value among the options" do
      let(:privilege_code) { "tier" }
      let(:value) { "option2" }

      it "stores the value" do
        expect(result).to be_success
        expect(stored_value(select_privilege)).to eq("option2")
      end
    end

    context "with a discarded value of the privilege" do
      let(:discarded_value) { create(:entitlement_value, organization:, entitlement:, privilege: integer_privilege, value: "10") }

      before { discarded_value.discard! }

      it "creates a new value and keeps the discarded one" do
        expect { result }.to change(Entitlement::EntitlementValue, :count).by(1)

        expect(result).to be_success
        expect(Entitlement::EntitlementValue.where(entitlement:, privilege: integer_privilege).pluck(:value)).to eq(["60"])
        expect(Entitlement::EntitlementValue.with_discarded.find(discarded_value.id)).to have_attributes(value: "10", deleted_at: discarded_value.deleted_at)
      end
    end

    context "with an existing value" do
      let(:entitlement_value) { create(:entitlement_value, organization:, entitlement:, privilege: integer_privilege, value: "10") }
      let(:value) { 70 }

      before do
        travel_to(2.days.ago) { entitlement_value }
        Entitlement::Entitlement.where(id: entitlement.id).update_all(updated_at: 2.days.ago) # rubocop:disable Rails/SkipsModelValidations
      end

      it "updates the value and touches the entitlement" do
        freeze_time do
          expect { result }.not_to change(Entitlement::EntitlementValue, :count)

          expect(result).to be_success
          expect(entitlement_value.reload.value).to eq("70")
          expect(entitlement.reload.updated_at).to eq(Time.current)
          expect(result.entitlement.updated_at).to eq(Time.current)
        end
      end

      context "when the entitlement already has the maximum number of values" do
        before do
          49.times do |index|
            privilege = create(:privilege, organization:, feature:, code: "extra_#{index}")
            create(:entitlement_value, organization:, entitlement:, privilege:)
          end
        end

        it "updates the value" do
          expect(entitlement.values.count).to eq(50)
          expect(result).to be_success
          expect(entitlement_value.reload.value).to eq("70")
        end
      end

      context "with a nil value" do
        let(:value) { nil }

        it "returns value_is_mandatory on value and keeps the value" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.codes).to eq(value: ["value_is_mandatory"])
          expect(entitlement_value.reload.value).to eq("10")
        end
      end

      context "with the entitlement_events flag" do
        let(:other_value) { create(:entitlement_value, organization:, entitlement:, privilege: string_privilege, value: "gold") }

        before do
          organization.enable_feature_flag!(:entitlement_events)
          allow(Utils::ActivityLog).to receive(:available?).and_return(true)
          other_value
        end

        it "sends one `plan_entitlement.updated` webhook" do
          expect { result }
            .to have_enqueued_job_after_commit(SendWebhookJob).with("plan_entitlement.updated", entitlement).exactly(:once)
        end

        it "produces a `plan_entitlement.updated` activity log with the old and new value" do
          result

          # Values are rendered newest privilege first: the string privilege, then the integer one.
          expect(Utils::ActivityLog).to have_received(:produce).with(
            entitlement, "plan_entitlement.updated", after_commit: true,
            changes: {
              "values" => [
                [{privilege_code: "label", value: "gold"}, {privilege_code: "max", value: 10}],
                [{privilege_code: "label", value: "gold"}, {privilege_code: "max", value: 70}]
              ]
            },
            activity_object: hash_including(lago_id: entitlement.id)
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).once
        end
      end

      context "with the same value once cast" do
        let(:value) { "10" }

        before { organization.enable_feature_flag!(:entitlement_events) }

        it "writes nothing, keeps updated_at and sends nothing" do
          updated_at = entitlement.reload.updated_at

          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result).to be_success
          expect(result.entitlement).to eq(entitlement)
          expect(entitlement_value.reload.updated_at).to eq(entitlement_value.created_at)
          expect(entitlement.reload.updated_at).to eq(updated_at)
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end

        context "with an integer sent for a string stored value" do
          let(:value) { 10 }

          it "writes nothing" do
            expect(result).to be_success
            expect(entitlement_value.reload.updated_at).to eq(entitlement_value.created_at)
          end
        end
      end
    end

    context "with a legacy boolean value sent back as true" do
      let(:privilege_code) { "sso" }
      let(:value) { true }
      let(:entitlement_value) { create(:entitlement_value, organization:, entitlement:, privilege: boolean_privilege, value: "t") }

      before do
        organization.enable_feature_flag!(:entitlement_events)
        entitlement_value
      end

      it "keeps the stored form and sends nothing" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)
        expect(result).to be_success
        expect(stored_value(boolean_privilege)).to eq("t")
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "with the entitlement_events flag" do
      let(:other_value) { create(:entitlement_value, organization:, entitlement:, privilege: string_privilege, value: "gold") }

      before do
        organization.enable_feature_flag!(:entitlement_events)
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        other_value
      end

      it "sends one `plan_entitlement.updated` webhook and no `plan.updated` webhook" do
        expect { result }
          .to have_enqueued_job_after_commit(SendWebhookJob).with("plan_entitlement.updated", entitlement).exactly(:once)
          .and not_have_enqueued_job(SendWebhookJob).with("plan.updated", anything)
      end

      it "produces one `plan_entitlement.updated` activity log with the values before and after" do
        result

        # Values are rendered newest privilege first: the select, string, boolean then integer privileges.
        expect(Utils::ActivityLog).to have_received(:produce).with(
          entitlement, "plan_entitlement.updated", after_commit: true,
          changes: {
            "values" => [
              [{privilege_code: "label", value: "gold"}],
              [{privilege_code: "label", value: "gold"}, {privilege_code: "max", value: 60}]
            ]
          },
          activity_object: hash_including(
            lago_id: entitlement.id,
            values: [{privilege_code: "label", value: "gold"}, {privilege_code: "max", value: 60}]
          )
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).once
      end

      context "when activity logs are not available" do
        before { allow(Utils::ActivityLog).to receive(:available?).and_return(false) }

        it "sends the webhook and produces no activity log" do
          expect { result }
            .to have_enqueued_job_after_commit(SendWebhookJob).with("plan_entitlement.updated", entitlement).exactly(:once)
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end

      context "when the value is invalid" do
        let(:value) { "abc" }

        it "sends nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result).not_to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end
    end

    context "without the entitlement_events flag" do
      before { allow(Utils::ActivityLog).to receive(:available?).and_return(true) }

      it "writes the value, logs nothing and sends no webhook" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect(result).to be_success
        expect(stored_value(integer_privilege)).to eq("60")
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "when the feature is not granted to the plan" do
      let(:other_feature) { create(:feature, organization:, code: "storage") }
      let(:feature_code) { "storage" }

      before { create(:privilege, :integer_type, organization:, feature: other_feature, code: "max") }

      it "returns a not found feature failure and creates nothing" do
        expect { result }
          .to not_change(Entitlement::Entitlement, :count)
          .and not_change(Entitlement::EntitlementValue, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when the feature is granted to another catalog plan only" do
      let(:other_catalog_plan) { create(:catalog_plan, organization:) }
      let(:plan) { other_catalog_plan }

      it "returns a not found feature failure and creates nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when the feature is discarded" do
      before { feature.discard! }

      it "returns a not found feature failure and writes nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when the entitlement is discarded" do
      before { entitlement.discard! }

      it "returns a not found feature failure and writes nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when the privilege does not exist" do
      let(:privilege_code) { "unknown" }

      it "returns a not found privilege failure" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("privilege")
      end
    end

    context "when the privilege belongs to another feature" do
      let(:storage) { create(:feature, organization:, code: "storage") }
      let(:privilege_code) { "quota" }

      before do
        create(:privilege, :integer_type, organization:, feature: storage, code: "quota")
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: storage)
      end

      it "returns a not found privilege failure and creates nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("privilege")
      end
    end

    context "when the privilege is discarded" do
      before { integer_privilege.discard! }

      it "returns a not found privilege failure" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("privilege")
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

      it "returns a not found plan failure and writes nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("plan")
      end
    end

    context "with a nil value and no stored value" do
      let(:value) { nil }

      it "returns value_is_mandatory on value and creates nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(value: ["value_is_mandatory"])
      end
    end

    context "with a string on an integer privilege" do
      let(:value) { "abc" }

      it "returns value_is_invalid on value" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(value: ["value_is_invalid"])
        expect(result.error.meta).to eq({})
      end
    end

    context "with a hash value" do
      let(:value) { {"a" => 1} }

      it "returns value_is_invalid on value" do
        expect(result.error.codes).to eq(value: ["value_is_invalid"])
      end
    end

    context "with an array value on a string privilege" do
      let(:privilege_code) { "label" }
      let(:value) { ["gold"] }

      it "returns value_is_invalid on value" do
        expect(result.error.codes).to eq(value: ["value_is_invalid"])
      end
    end

    context "with a select value outside the options" do
      let(:privilege_code) { "tier" }
      let(:value) { "option9" }

      it "returns value_not_in_select_options on value with the allowed values" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(value: ["value_not_in_select_options"])
        expect(result.error.meta).to eq(value: {allowed_values: ["option1", "option2", "option3"]})
      end
    end

    context "when the entitlement already has the maximum number of values" do
      before do
        50.times do |index|
          privilege = create(:privilege, organization:, feature:, code: "extra_#{index}")
          create(:entitlement_value, organization:, entitlement:, privilege:)
        end
      end

      it "returns too_many_values on base and creates nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.codes).to eq(base: ["too_many_values"])
        expect(result.error.meta).to eq(base: {max_items: 50})
      end

      context "when one of them is discarded" do
        before { Entitlement::EntitlementValue.where(entitlement:).order(:id).first.discard! }

        it "creates the value" do
          expect { result }.to change(Entitlement::EntitlementValue, :count).by(1)
          expect(result).to be_success
        end
      end

      context "with a nil value" do
        let(:value) { nil }

        it "returns value_is_mandatory on value rather than too_many_values" do
          expect { result }.not_to change(Entitlement::EntitlementValue, :count)
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.codes).to eq(value: ["value_is_mandatory"])
        end
      end

      context "with an empty string on a string privilege" do
        let(:privilege_code) { "label" }
        let(:value) { "" }

        it "returns value_is_mandatory on value rather than too_many_values" do
          expect { result }.not_to change(Entitlement::EntitlementValue, :count)
          expect(result.error.codes).to eq(value: ["value_is_mandatory"])
        end
      end
    end

    context "when the insert hits the value unique index" do
      before do
        # A concurrent writer inserts the same value after this one read the entitlement values.
        allow(Entitlement::EntitlementValue).to receive(:new).and_wrap_original do |original, *args, **attributes|
          original.call(*args, **attributes).save!
          original.call(*args, **attributes)
        end
      end

      it "answers value_already_exist on privilege and writes nothing" do
        expect { result }.not_to change(Entitlement::EntitlementValue, :count)
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(privilege: ["value_already_exist"])
      end
    end
  end
end
