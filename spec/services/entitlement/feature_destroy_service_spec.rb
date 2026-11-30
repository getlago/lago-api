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

      before do
        feature_removal
        privilege_removal
        other_feature_removal
        other_organization_removal
        subscription_removal
      end

      it "discards the contract removals of the feature and of its privileges only" do
        freeze_time do
          subject

          expect(feature_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          expect(privilege_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          expect(other_feature_removal.reload.deleted_at).to be_nil
          expect(other_organization_removal.reload.deleted_at).to be_nil
          expect(subscription_removal.reload.deleted_at).to be_nil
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
    end

    context "with catalog plans and contracts" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog entitlement_events]) }
      let(:feature) { create(:feature, organization:, code: "seats") }
      let(:privilege1) { create(:privilege, organization:, feature:, code: "max", value_type: "integer") }
      let(:privilege2) { create(:privilege, organization:, feature:, code: "sso", value_type: "boolean") }

      let(:basic) { create(:plan, organization:, code: "basic") }
      let(:premium) { create(:catalog_plan, organization:, code: "premium") }
      let(:silver) { create(:catalog_plan, organization:, code: "silver") }
      let(:old) { create(:catalog_plan, organization:, code: "old") }
      let(:premium_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: premium, feature:) }
      let(:silver_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: silver, feature:) }
      let(:old_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: old, feature:) }

      let(:contract_123) { create(:contract, organization:, catalog_plan: premium) }
      let(:contract_456) { create(:contract, organization:, catalog_plan: premium) }
      let(:contract_privilege_removed) { create(:contract, organization:, catalog_plan: premium) }
      let(:contract_feature_removed) { create(:contract, organization:, catalog_plan: premium) }

      let(:other_organization) { create(:organization, feature_flags: %w[product_catalog entitlement_events]) }
      let(:other_feature) { create(:feature, organization: other_organization, code: "seats") }
      let(:other_max) { create(:privilege, organization: other_organization, feature: other_feature, code: "max", value_type: "integer") }
      let(:other_catalog_plan) { create(:catalog_plan, organization: other_organization, code: "premium") }
      let(:other_entitlement) do
        create(:entitlement, :catalog_plan, organization: other_organization, catalog_plan: other_catalog_plan, feature: other_feature)
      end
      let(:other_contract) { create(:contract, organization: other_organization, catalog_plan: other_catalog_plan) }

      let(:created_at) { 2.days.ago.change(usec: 0) }

      let(:premium_values) { [{privilege_code: "max", value: 50}, {privilege_code: "sso", value: true}] }
      let(:contract_123_render) do
        {
          lago_contract_id: contract_123.id, feature_code: "seats", source: "plan",
          values: [
            {privilege_code: "max", value: 60, plan_value: 50, source: "contract"},
            {privilege_code: "sso", value: true, plan_value: true, source: "plan"}
          ]
        }
      end
      # Its removal of max leaves it the sso of the plan.
      let(:contract_privilege_removed_render) do
        {
          lago_contract_id: contract_privilege_removed.id, feature_code: "seats", source: "plan",
          values: [{privilege_code: "sso", value: true, plan_value: true, source: "plan"}]
        }
      end

      before do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        allow(Utils::KafkaProducer).to receive(:produce_async)

        travel_to(created_at) do
          # Newest privilege first in the renders: max, then sso.
          privilege1.update!(created_at: created_at + 2.seconds)
          privilege2.update!(created_at: created_at + 1.second)

          create(:entitlement_value, organization:, entitlement: create(:entitlement, organization:, plan: basic, feature:), privilege: privilege1, value: "5")
          create(:entitlement_value, organization:, entitlement: premium_entitlement, privilege: privilege1, value: "50")
          create(:entitlement_value, organization:, entitlement: premium_entitlement, privilege: privilege2, value: "true")
          silver_entitlement
          create(:entitlement_value, organization:, entitlement: old_entitlement, privilege: privilege1, value: "20")

          contract_entitlement = create(:entitlement, :contract, organization:, contract: contract_123, feature:)
          create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: privilege1, value: "60")
          contract_456
          create(:subscription_feature_removal, :contract, organization:, contract: contract_privilege_removed, privilege: privilege1)
          create(:subscription_feature_removal, :contract, organization:, contract: contract_feature_removed, feature:)

          create(:entitlement_value, organization: other_organization, entitlement: other_entitlement, privilege: other_max, value: "70")
          other_contract_entitlement = create(:entitlement, :contract, organization: other_organization, contract: other_contract, feature: other_feature)
          create(:entitlement_value, organization: other_organization, entitlement: other_contract_entitlement, privilege: other_max, value: "80")
        end
        old.discard!
      end

      def sent_webhooks
        ActiveJob::Base.queue_adapter.enqueued_jobs
          .select { it[:job] == SendWebhookJob }
          .map { ActiveJob::Arguments.deserialize(it[:args]) }
      end

      it "sends `plan_entitlement.deleted` to every kept catalog plan entitlement of the feature, with its values before the delete" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with(
          "plan_entitlement.deleted", premium_entitlement, {values: premium_values, feature_code: "seats"}
        ).exactly(:once)

        expect(sent_webhooks.select { it.first == "plan_entitlement.deleted" }).to eq(
          [
            ["plan_entitlement.deleted", premium_entitlement, {values: premium_values, feature_code: "seats"}],
            ["plan_entitlement.deleted", silver_entitlement, {values: [], feature_code: "seats"}]
          ].sort_by { it[1].id }
        )
      end

      it "logs `plan_entitlement.deleted` under the catalog plan entitlement with its render before the delete" do
        freeze_time do
          subject

          expect(Utils::ActivityLog).to have_received(:produce).with(
            premium_entitlement, "plan_entitlement.deleted", after_commit: true,
            changes: {"values" => [premium_values, nil]},
            activity_object: {
              lago_id: premium_entitlement.id,
              plan_code: "premium",
              feature_code: "seats",
              values: premium_values,
              created_at: created_at.iso8601,
              updated_at: Time.current.iso8601,
              deleted_at: Time.current.iso8601
            }
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).with(anything, "plan_entitlement.deleted", anything).twice
        end
      end

      it "performs the `plan_entitlement.deleted` job after the feature is discarded" do
        freeze_time do
          perform_enqueued_jobs(only: SendWebhookJob) { subject }

          expect(Webhook.find_by(webhook_type: "plan_entitlement.deleted", object_id: premium_entitlement.id).payload).to eq(
            "webhook_type" => "plan_entitlement.deleted",
            "object_type" => "plan_entitlement",
            "organization_id" => organization.id,
            "plan_entitlement" => {
              "lago_id" => premium_entitlement.id,
              "plan_code" => "premium",
              "feature_code" => "seats",
              "values" => [{"privilege_code" => "max", "value" => 50}, {"privilege_code" => "sso", "value" => true}],
              "created_at" => created_at.iso8601,
              "updated_at" => Time.current.iso8601,
              "deleted_at" => Time.current.iso8601
            }
          )
        end
      end

      it "sends `contract_entitlement.deleted` to the contracts the feature applied to, with their render before the delete" do
        subject

        expect(sent_webhooks.select { it.first.start_with?("contract_entitlement.") }).to eq(
          [
            ["contract_entitlement.deleted", contract_123, {contract_entitlement: contract_123_render}],
            ["contract_entitlement.deleted", contract_privilege_removed, {contract_entitlement: contract_privilege_removed_render}]
          ].sort_by { it[1].id }
        )
      end

      it "logs `contract_entitlement.deleted` under each contract the feature applied to" do
        subject

        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract_123, "contract_entitlement.deleted", after_commit: true,
          activity_object: contract_123_render,
          changes: {"values" => [contract_123_render[:values], nil]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract_privilege_removed, "contract_entitlement.deleted", after_commit: true,
          activity_object: contract_privilege_removed_render,
          changes: {"values" => [contract_privilege_removed_render[:values], nil]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).with(anything, a_string_starting_with("contract_entitlement."), anything).twice
      end

      it "sends nothing to a contract that only inherits or that removed the feature, nor to a discarded catalog plan" do
        subject

        [contract_456, contract_feature_removed, old_entitlement].each do |record|
          expect(Utils::ActivityLog).not_to have_received(:produce).with(record, anything, anything)
        end
        expect(sent_webhooks.map(&:second)).not_to include(contract_456, contract_feature_removed, old_entitlement)
      end

      it "keeps the legacy plan.updated and feature.deleted webhooks" do
        subject

        expect(sent_webhooks.select { %w[plan.updated feature.deleted].include?(it.first) })
          .to eq([["plan.updated", basic], ["feature.deleted", feature]])
      end

      it "sends nothing for the feature of another organization and leaves it untouched" do
        subject

        expect(sent_webhooks.map(&:second)).not_to include(other_entitlement, other_contract, other_feature)
        expect(other_entitlement.reload.values.map(&:value)).to eq(["70"])
        expect(other_feature.reload).not_to be_discarded
      end

      context "when activity logs cannot be sent" do
        before { allow(Utils::ActivityLog).to receive(:available?).and_return(false) }

        it "sends the webhooks without logs" do
          subject

          expect(sent_webhooks.select { it.first.end_with?("_entitlement.deleted") }.map(&:second))
            .to eq([premium_entitlement, silver_entitlement].sort_by(&:id) + [contract_123, contract_privilege_removed].sort_by(&:id))
          expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, a_string_matching(/_entitlement\./), anything)
        end
      end

      context "when neither an activity log nor a webhook can be sent" do
        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(false)
          organization.webhook_endpoints.destroy_all
          allow(Entitlement::SubscriptionEntitlement).to receive(:for_contract_feature).and_call_original
          allow(V2::PlanEntitlementSerializer).to receive(:new).and_call_original
        end

        it "reads and sends no entitlement event" do
          subject

          expect(Entitlement::SubscriptionEntitlement).not_to have_received(:for_contract_feature)
          expect(V2::PlanEntitlementSerializer).not_to have_received(:new)
          expect(sent_webhooks.select { it.first.end_with?("_entitlement.deleted") }).to eq([])
        end
      end

      context "when the feature is not found" do
        it "sends no entitlement event" do
          result = described_class.call(feature: nil)

          expect(result).to be_failure
          expect(sent_webhooks).to eq([])
          expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, a_string_matching(/_entitlement\./), anything)
        end
      end

      context "without the entitlement_events flag" do
        before do
          organization.disable_feature_flag!(:entitlement_events)
          allow(Entitlement::SubscriptionEntitlement).to receive(:for_contract_feature).and_call_original
          allow(V2::PlanEntitlementSerializer).to receive(:new).and_call_original
        end

        it "sends only the feature and legacy plan webhooks, and reads and logs no entitlement" do
          subject

          expect(sent_webhooks).to eq([["plan.updated", basic], ["feature.deleted", feature]])
          expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, a_string_matching(/_entitlement\./), anything)
          expect(Entitlement::SubscriptionEntitlement).not_to have_received(:for_contract_feature)
          expect(V2::PlanEntitlementSerializer).not_to have_received(:new)
        end
      end
    end
  end
end
