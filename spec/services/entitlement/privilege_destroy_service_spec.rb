# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::PrivilegeDestroyService do
  subject { described_class.call(privilege:) }

  let_it_be(:organization, refind: true) { create(:organization) }
  let(:feature) { create(:feature, organization:) }
  let(:privilege) { create(:privilege, feature:, code: "max_admins", value_type: "integer") }

  before do
    privilege.reload
  end

  describe "#call", :premium do
    it "discards the privilege" do
      expect { subject }.to change { privilege.reload.discarded? }.from(false).to(true)
    end

    it "returns the privilege in the result" do
      result = subject

      expect(result).to be_success
      expect(result.privilege).to eq(privilege)
    end

    it "sends feature.updated webhook" do
      expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("feature.updated", feature)
    end

    it "produces an activity log" do
      subject
      expect(Utils::ActivityLog).to have_produced("feature.updated").after_commit.with(feature)
    end

    context "when privilege is nil" do
      it "returns a not found failure" do
        result = described_class.call(privilege: nil)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("privilege")
      end
    end

    context "when the privilege is discarded between its lookup and the lock" do
      before do
        # Another instance discards it, so the loaded one is stale.
        Entitlement::Privilege.find(privilege.id).discard!
      end

      it "returns a not found failure and sends no webhook" do
        expect { subject }.not_to have_enqueued_job(SendWebhookJob)

        expect(subject).to be_failure
        expect(subject.error).to be_a(BaseService::NotFoundFailure)
        expect(subject.error.resource).to eq("privilege")
      end
    end

    context "when the feature is discarded between the lookup and the lock" do
      before do
        # Another instance discards it, so the loaded one is stale.
        Entitlement::Feature.find(feature.id).discard!
      end

      it "returns a not found failure and sends no webhook" do
        expect { subject }.not_to have_enqueued_job(SendWebhookJob)

        expect(subject).to be_failure
        expect(subject.error.resource).to eq("privilege")
        expect(Entitlement::Privilege.find(privilege.id)).not_to be_discarded
      end
    end

    context "with removals" do
      let(:contract) { create(:contract, organization:) }
      let(:other_privilege) { create(:privilege, feature:, code: "has_root", value_type: "boolean") }
      let(:privilege_removal) { create(:subscription_feature_removal, :contract, contract:, privilege:) }
      let(:other_privilege_removal) { create(:subscription_feature_removal, :contract, contract:, privilege: other_privilege) }
      let(:subscription_removal) { create(:subscription_feature_removal, privilege:) }

      before do
        privilege_removal
        other_privilege_removal
        subscription_removal
      end

      it "discards the contract removals of the privilege only" do
        freeze_time do
          expect(subject).to be_success

          expect(privilege_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          expect(other_privilege_removal.reload.deleted_at).to be_nil
          expect(subscription_removal.reload.deleted_at).to be_nil
        end
      end
    end

    context "when privilege has entitlements" do
      let(:entitlement) { create(:entitlement, feature:) }
      let(:entitlement_value) { create(:entitlement_value, entitlement:, privilege:, value: "10") }

      before do
        entitlement_value
      end

      it "discards all related entitlement values" do
        expect { subject }.to change(Entitlement::EntitlementValue, :count).by(-1)
      end

      it "sends `plan.updated` webhook" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", entitlement.plan)
      end

      it "produces plan.updated logs" do
        subject
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(entitlement.plan)
      end
    end

    context "with catalog plans and contracts" do
      let(:feature) { create(:feature, organization:, code: "seats") }
      let(:privilege) { create(:privilege, organization:, feature:, code: "max", value_type: "integer") }
      let(:sso) { create(:privilege, organization:, feature:, code: "sso", value_type: "boolean") }
      let(:level) { create(:privilege, organization:, feature:, code: "level", value_type: "integer") }

      let(:basic) { create(:plan, organization:, code: "basic") }
      let(:premium) { create(:catalog_plan, organization:, code: "premium") }
      let(:silver) { create(:catalog_plan, organization:, code: "silver") }
      let(:old) { create(:catalog_plan, organization:, code: "old") }
      let(:premium_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: premium, feature:) }
      let(:silver_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: silver, feature:) }
      let(:old_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: old, feature:) }

      let(:contract_123) { create(:contract, organization:, catalog_plan: premium) }
      let(:contract_456) { create(:contract, organization:, catalog_plan: premium) }
      let(:contract_789) { create(:contract, organization:, catalog_plan: silver) }
      let(:contract_removed) { create(:contract, organization:, catalog_plan: premium) }

      let(:other_organization) { create(:organization) }
      let(:other_feature) { create(:feature, organization: other_organization, code: "seats") }
      let(:other_max) { create(:privilege, organization: other_organization, feature: other_feature, code: "max", value_type: "integer") }
      let(:other_catalog_plan) { create(:catalog_plan, organization: other_organization, code: "premium") }
      let(:other_entitlement) do
        create(:entitlement, :catalog_plan, organization: other_organization, catalog_plan: other_catalog_plan, feature: other_feature)
      end
      let(:other_contract) { create(:contract, organization: other_organization, catalog_plan: other_catalog_plan) }

      let(:created_at) { 2.days.ago.change(usec: 0) }

      before do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        allow(Utils::KafkaProducer).to receive(:produce_async)
        organization.enable_feature_flag!(:entitlement_events)
        other_organization.enable_feature_flag!(:entitlement_events)

        travel_to(created_at) do
          # Newest privilege first in the renders: max, then level, then sso.
          privilege.update!(created_at: created_at + 3.seconds)
          sso.update!(created_at: created_at + 1.second)
          level.update!(created_at: created_at + 2.seconds)

          create(:entitlement_value, organization:, entitlement: create(:entitlement, organization:, plan: basic, feature:), privilege:, value: "5")
          create(:entitlement_value, organization:, entitlement: premium_entitlement, privilege:, value: "50")
          create(:entitlement_value, organization:, entitlement: premium_entitlement, privilege: sso, value: "true")
          create(:entitlement_value, organization:, entitlement: silver_entitlement, privilege: sso, value: "true")
          create(:entitlement_value, organization:, entitlement: silver_entitlement, privilege: level, value: "3")
          create(:entitlement_value, organization:, entitlement: old_entitlement, privilege:, value: "20")

          contract_entitlement = create(:entitlement, :contract, organization:, contract: contract_123, feature:)
          create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: "60")
          contract_456
          create(:subscription_feature_removal, :contract, organization:, contract: contract_789, privilege: level)
          create(:subscription_feature_removal, :contract, organization:, contract: contract_removed, feature:)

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

      it "sends one `plan_entitlement.updated` webhook to the catalog plan entitlement with a value for the privilege" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan_entitlement.updated", premium_entitlement).exactly(:once)

        expect(sent_webhooks.select { it.first == "plan_entitlement.updated" }).to eq([["plan_entitlement.updated", premium_entitlement]])
      end

      it "touches the updated_at of the catalog plan entitlement with a value for the privilege only" do
        freeze_time do
          subject

          expect(premium_entitlement.reload.updated_at).to eq(Time.current)
          expect(silver_entitlement.reload.updated_at).to eq(created_at)
          expect(Entitlement::Entitlement.unscoped.find(old_entitlement.id).updated_at).to eq(created_at)
          expect(other_entitlement.reload.updated_at).to eq(created_at)
        end
      end

      it "logs `plan_entitlement.updated` under the catalog plan entitlement with its values before and after" do
        freeze_time do
          subject

          expect(Utils::ActivityLog).to have_received(:produce).with(
            premium_entitlement, "plan_entitlement.updated", after_commit: true,
            changes: {
              "values" => [
                [{privilege_code: "max", value: 50}, {privilege_code: "sso", value: true}],
                [{privilege_code: "sso", value: true}]
              ]
            },
            activity_object: {
              lago_id: premium_entitlement.id,
              plan_code: "premium",
              feature_code: "seats",
              values: [{privilege_code: "sso", value: true}],
              created_at: created_at.iso8601,
              updated_at: Time.current.iso8601,
              deleted_at: nil
            }
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).with(anything, "plan_entitlement.updated", anything).once
        end
      end

      it "sends `contract_entitlement.updated` to the contracts with their own rows, with the renders before and after" do
        subject

        contract_webhooks = sent_webhooks.select { it.first.start_with?("contract_entitlement.") }
        expect(contract_webhooks).to eq(
          [
            [
              "contract_entitlement.updated", contract_123,
              {
                contract_entitlement: {
                  lago_contract_id: contract_123.id, feature_code: "seats", source: "plan",
                  values: [{privilege_code: "sso", value: true, plan_value: true, source: "plan"}]
                }
              }
            ],
            [
              "contract_entitlement.updated", contract_789,
              {
                contract_entitlement: {
                  lago_contract_id: contract_789.id, feature_code: "seats", source: "plan",
                  values: [{privilege_code: "sso", value: true, plan_value: true, source: "plan"}]
                }
              }
            ]
          ].sort_by { it[1].id }
        )
      end

      it "logs `contract_entitlement.updated` under each contract with its own rows, even when its render is unchanged" do
        subject

        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract_123, "contract_entitlement.updated", after_commit: true,
          activity_object: {
            lago_contract_id: contract_123.id, feature_code: "seats", source: "plan",
            values: [{privilege_code: "sso", value: true, plan_value: true, source: "plan"}]
          },
          changes: {
            "values" => [
              [
                {privilege_code: "max", value: 60, plan_value: 50, source: "contract"},
                {privilege_code: "sso", value: true, plan_value: true, source: "plan"}
              ],
              [{privilege_code: "sso", value: true, plan_value: true, source: "plan"}]
            ]
          }
        ).once
        # The removal of level is its own row: its render loses nothing, it is told all the same.
        silver_values = [{privilege_code: "sso", value: true, plan_value: true, source: "plan"}]
        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract_789, "contract_entitlement.updated", after_commit: true,
          activity_object: {lago_contract_id: contract_789.id, feature_code: "seats", source: "plan", values: silver_values},
          changes: {"values" => [silver_values, silver_values]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).with(anything, a_string_starting_with("contract_entitlement."), anything).twice
      end

      it "sends nothing to a contract that only inherits or that removed the feature" do
        subject

        expect(Utils::ActivityLog).not_to have_received(:produce).with(contract_456, anything, anything)
        expect(Utils::ActivityLog).not_to have_received(:produce).with(contract_removed, anything, anything)
        expect(sent_webhooks.map(&:second)).not_to include(contract_456, contract_removed)
      end

      it "sends nothing for the entitlement of a discarded catalog plan with a value for the privilege" do
        subject

        expect(sent_webhooks.map(&:second)).not_to include(old_entitlement)
        expect(Utils::ActivityLog).not_to have_received(:produce).with(old_entitlement, anything, anything)
      end

      it "keeps the legacy plan.updated and feature.updated webhooks" do
        subject

        expect(sent_webhooks.select { %w[plan.updated feature.updated].include?(it.first) })
          .to eq([["plan.updated", basic], ["feature.updated", feature]])
      end

      it "sends nothing for the feature of another organization" do
        subject

        expect(sent_webhooks.map(&:second)).not_to include(other_entitlement, other_contract, other_feature)
        expect(other_entitlement.values.reload.map(&:value)).to eq(["70"])
      end

      context "with a contract-only grant of the privilege alone" do
        let(:contract_only) { create(:contract, organization:) }

        before do
          contract_entitlement = create(:entitlement, :contract, organization:, contract: contract_only, feature:)
          create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: "7")
        end

        it "sends `contract_entitlement.updated` with the grant left without values" do
          subject

          render = {lago_contract_id: contract_only.id, feature_code: "seats", source: "contract", values: []}
          expect(sent_webhooks.select { it.second == contract_only })
            .to eq([["contract_entitlement.updated", contract_only, {contract_entitlement: render}]])
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract_only, "contract_entitlement.updated", after_commit: true,
            activity_object: render,
            changes: {"values" => [[{privilege_code: "max", value: 7, plan_value: nil, source: "contract"}], []]}
          ).once
        end
      end

      context "when neither an activity log nor a webhook can be sent" do
        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(false)
          organization.webhook_endpoints.destroy_all
          allow(Entitlement::SubscriptionEntitlement).to receive(:for_contract_feature).and_call_original
        end

        it "reads no contract entitlement and sends no entitlement event, but still touches the catalog plan entitlement" do
          freeze_time do
            subject

            expect(Entitlement::SubscriptionEntitlement).not_to have_received(:for_contract_feature)
            # The legacy plan.updated jobs are pushed in bulk, which skips the endpoint check.
            expect(sent_webhooks).to eq([["plan.updated", basic]])
            expect(premium_entitlement.reload.updated_at).to eq(Time.current)
          end
        end
      end

      context "when activity logs cannot be sent" do
        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(false)
          allow(V2::PlanEntitlementSerializer).to receive(:new).and_call_original
        end

        it "sends the webhooks without logs, and renders no catalog plan entitlement" do
          expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan_entitlement.updated", premium_entitlement).exactly(:once)

          expect(sent_webhooks.select { it.first == "contract_entitlement.updated" }.map(&:second)).to eq([contract_123, contract_789].sort_by(&:id))
          expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, a_string_matching(/_entitlement\./), anything)
          expect(V2::PlanEntitlementSerializer).not_to have_received(:new)
        end
      end

      context "without the entitlement_events flag" do
        before do
          organization.disable_feature_flag!(:entitlement_events)
          allow(Entitlement::SubscriptionEntitlement).to receive(:for_contract_feature).and_call_original
          allow(V2::PlanEntitlementSerializer).to receive(:new).and_call_original
        end

        it "sends only the feature and legacy plan webhooks, reads and logs no entitlement, and still touches the catalog plan entitlement" do
          freeze_time do
            subject

            expect(sent_webhooks).to eq([["plan.updated", basic], ["feature.updated", feature]])
            expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, a_string_matching(/_entitlement\./), anything)
            expect(premium_entitlement.reload.updated_at).to eq(Time.current)
            expect(Entitlement::SubscriptionEntitlement).not_to have_received(:for_contract_feature)
            expect(V2::PlanEntitlementSerializer).not_to have_received(:new)
          end
        end
      end
    end
  end
end
