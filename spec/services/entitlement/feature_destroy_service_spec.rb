# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::FeatureDestroyService do
  subject { described_class.call(feature:) }

  let_it_be(:organization) { create(:organization) }
  let(:feature) { create(:feature, organization:) }
  let(:privilege1) { create(:privilege, feature:, code: "max_admins", value_type: "integer") }
  let(:privilege2) { create(:privilege, feature:, code: "has_root", value_type: "boolean") }

  before do
    privilege1
    privilege2
    feature.reload
  end

  describe "#call", :premium do
    it "discards the feature" do
      expect { subject }.to change { feature.reload.discarded? }.from(false).to(true)
    end

    it "discards all privileges associated with the feature" do
      expect { subject }.to change(feature.privileges, :count).by(-2)
    end

    it "returns the feature in the result" do
      result = subject

      expect(result).to be_success
      expect(result.feature).to eq(feature)
    end

    it "sends feature.deleted webhook" do
      expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("feature.deleted", feature)
    end

    it "produces an activity log" do
      result = subject
      expect(Utils::ActivityLog).to have_produced("feature.deleted").after_commit.with(result.feature)
    end

    context "when feature is nil" do
      it "returns a not found failure" do
        result = described_class.call(feature: nil)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when feature is already discarded" do
      before { feature.discard! }

      it "returns a not found failure" do
        result = subject

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when the feature is discarded in the database after it is loaded" do
      before do
        # Another instance discards it, so the loaded one is stale.
        Entitlement::Feature.find(feature.id).discard!
      end

      it "returns a not found failure and sends no webhook" do
        result = nil
        expect { result = subject }.not_to have_enqueued_job(SendWebhookJob)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when a privilege is inserted after the feature is loaded" do
      let(:late_privilege) { create(:privilege, feature: Entitlement::Feature.find(feature.id), code: "late") }

      before { late_privilege }

      it "discards it with the feature" do
        expect { subject }.to change { late_privilege.reload.discarded? }.from(false).to(true)
      end
    end

    context "when a privilege create runs concurrently" do
      let(:privileges) { feature.privileges }

      before do
        # lock! reloads the feature, which drops its cached privileges relation: keep the spied one.
        allow(feature).to receive(:privileges).and_return(privileges)
        allow(feature).to receive(:lock!).and_call_original
        allow(privileges).to receive(:discard_all!).and_call_original
      end

      it "locks the feature, as the create does, before discarding its privileges" do
        subject

        expect(feature).to have_received(:lock!).ordered
        expect(privileges).to have_received(:discard_all!).ordered
      end
    end

    context "when feature has no privileges" do
      before do
        privilege1.discard!
        privilege2.discard!
      end

      it "still discards the feature successfully" do
        expect { subject }.to change { feature.reload.discarded? }.from(false).to(true)
      end
    end

    context "with removals" do
      let(:contract) { create(:contract, organization:) }
      let(:other_feature) { create(:feature, organization:) }
      let(:other_organization_feature) { create(:feature, organization: create(:organization)) }
      let(:feature_removal) { create(:subscription_feature_removal, :contract, contract:, feature:) }
      let(:privilege_removal) { create(:subscription_feature_removal, :contract, contract:, privilege: privilege1) }
      let(:other_feature_removal) { create(:subscription_feature_removal, :contract, contract:, feature: other_feature) }
      let(:other_organization_removal) { create(:subscription_feature_removal, :contract, feature: other_organization_feature) }
      let(:subscription_removal) { create(:subscription_feature_removal, feature:) }
      let(:subscription_privilege_removal) { create(:subscription_feature_removal, privilege: privilege2) }
      let(:other_feature_subscription_removal) { create(:subscription_feature_removal, feature: other_feature) }

      before do
        feature_removal
        privilege_removal
        other_feature_removal
        other_organization_removal
        subscription_removal
        subscription_privilege_removal
        other_feature_subscription_removal
      end

      it "discards the removals of every owner of the feature and of its privileges only" do
        freeze_time do
          subject

          expect(feature_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          expect(privilege_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          expect(other_feature_removal.reload.deleted_at).to be_nil
          expect(other_organization_removal.reload.deleted_at).to be_nil
          expect(subscription_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          expect(subscription_privilege_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          expect(other_feature_subscription_removal.reload.deleted_at).to be_nil
        end
      end
    end

    context "when feature is attached to a plan" do
      let(:entitlement) { create(:entitlement, feature:) }
      let(:privilege1_value) { create(:entitlement_value, entitlement:, privilege: privilege1, value: 10) }
      let(:privilege2_value) { create(:entitlement_value, entitlement:, privilege: privilege2, value: true) }

      before do
        privilege1_value
        privilege2_value
      end

      it "discard all values and entitlement and send webhooks" do
        expect { subject }.to change(feature.entitlement_values, :count).from(2).to(0)
          .and change(feature.entitlements, :count).from(1).to(0)
          .and have_enqueued_job(SendWebhookJob).with("feature.deleted", feature)
          .and have_enqueued_job(SendWebhookJob).with("plan.updated", entitlement.plan)
      end

      it "produces plan.updated logs" do
        subject
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(entitlement.plan)
      end

      context "when the feature is also on a plan whose entitlement is discarded" do
        let(:discarded_entitlement) { create(:entitlement, feature:, deleted_at: Time.current) }

        before { discarded_entitlement }

        it "notifies only the plans with a kept entitlement" do
          expect { subject }.to have_enqueued_job(SendWebhookJob).with("plan.updated", entitlement.plan)
            .and not_have_enqueued_job(SendWebhookJob).with("plan.updated", discarded_entitlement.plan)
          expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(entitlement.plan)
          expect(Utils::ActivityLog).not_to have_produced("plan.updated").after_commit.with(discarded_entitlement.plan)
        end
      end
    end

    context "when several plans hold entitlements of the feature" do
      let(:entitlements) { create_list(:entitlement, 3, feature:) }
      let(:values) do
        entitlements.flat_map do |entitlement|
          [
            create(:entitlement_value, entitlement:, privilege: privilege1, value: "10"),
            create(:entitlement_value, entitlement:, privilege: privilege2, value: "true")
          ]
        end
      end
      let(:discarded_at) { 2.days.ago.beginning_of_day }
      let(:discarded_entitlement) { create(:entitlement, feature:, deleted_at: discarded_at, updated_at: discarded_at) }
      let(:discarded_value) do
        create(
          :entitlement_value,
          entitlement: entitlements.first,
          privilege: privilege1,
          value: "5",
          deleted_at: discarded_at,
          updated_at: discarded_at
        )
      end
      let(:other_feature) { create(:feature, organization:) }
      let(:other_entitlement) { create(:entitlement, feature: other_feature, plan: entitlements.first.plan) }
      let(:other_value) do
        create(:entitlement_value, entitlement: other_entitlement, privilege: create(:privilege, feature: other_feature), value: "1")
      end

      before do
        discarded_entitlement
        discarded_value
        values
        other_value
      end

      it "discards the kept entitlements and values of the feature only" do
        travel_to(1.hour.from_now.beginning_of_hour) do
          subject

          expect((entitlements + values).map { it.reload.attributes.values_at("deleted_at", "updated_at") })
            .to all(eq([Time.current, Time.current]))
          expect(discarded_entitlement.reload).to have_attributes(deleted_at: discarded_at, updated_at: discarded_at)
          expect(discarded_value.reload).to have_attributes(deleted_at: discarded_at, updated_at: discarded_at)
          expect(other_entitlement.reload.deleted_at).to be_nil
          expect(other_value.reload.deleted_at).to be_nil
        end
      end

      it "sends one UPDATE per table" do
        statements = capture_sql { subject }

        expect(statements.grep(/UPDATE "entitlement_entitlement_values"/).size).to eq(1)
        expect(statements.grep(/UPDATE "entitlement_entitlements"/).size).to eq(1)
      end
    end

    context "when a plan entitlement is committed while the delete waits for the feature lock" do
      let(:plan) { create(:plan, organization:) }

      before do
        allow(feature).to receive(:lock!).and_wrap_original do |original, *args|
          # Stands for a write that inserted the entitlement before the lock and committed while the delete waited.
          create(:entitlement, feature:, plan:)
          original.call(*args)
        end
      end

      it "discards the entitlement and notifies its plan" do
        expect { subject }.to have_enqueued_job(SendWebhookJob).with("plan.updated", plan)
        expect(Entitlement::Entitlement.where(entitlement_feature_id: feature.id).count).to eq(0)
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      end
    end
  end
end
