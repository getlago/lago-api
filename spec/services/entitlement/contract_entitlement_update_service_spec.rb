# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementUpdateService do
  subject(:result) { described_class.call(contract:, entitlements_params:) }

  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:seats) { create(:feature, organization:, code: "seats") }
  let_it_be(:seats_max) { create(:privilege, organization:, feature: seats, code: "max", value_type: "integer") }
  let_it_be(:seats_sso) { create(:privilege, organization:, feature: seats, code: "sso", value_type: "boolean") }
  let_it_be(:seats_tier) do
    create(:privilege, organization:, feature: seats, code: "tier", value_type: "select", config: {select_options: %w[gold silver]})
  end
  let_it_be(:storage) { create(:feature, organization:, code: "storage") }
  let_it_be(:storage_limit) { create(:privilege, organization:, feature: storage, code: "limit", value_type: "integer") }
  let_it_be(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }

  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:entitlements_params) { {"seats" => {"max" => 60}} }

  before_all do
    create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: seats_max, value: "50")
    create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: seats_sso, value: "true")
  end

  # The effective values of a feature, as the contract read renders them.
  def effective_values(code)
    entitlement = Entitlement::SubscriptionEntitlement.for_contract(contract).find { it.code == code }
    entitlement&.privileges&.to_h { [it.code, Utils::Entitlement.cast_value(it.value, it.value_type)] }
  end

  describe "#call" do
    it "stores the value as an override of the catalog plan" do
      expect(result).to be_success

      contract_entitlement = contract.entitlements.sole
      expect(contract_entitlement.feature).to eq(seats)
      expect(contract_entitlement.values.map { [it.privilege.code, it.value] }).to eq([["max", "60"]])
      expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
      expect(plan_entitlement.values.reload.map(&:value)).to contain_exactly("50", "true")
    end

    it "returns every entitlement of the contract" do
      max = result.entitlements.sole.privileges.find { it.code == "max" }

      expect(result.entitlements.map { [it.contract, it.code] }).to eq([[contract, "seats"]])
      expect([max.plan_value, max.subscription_value]).to eq(%w[50 60])
    end

    it "logs nothing without the entitlement_events feature flag" do
      result

      expect(Utils::ActivityLog).not_to have_received(:produce)
    end

    context "with the entitlement_events feature flag" do
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      it "logs the changed entitlement under the contract, with its values before and after" do
        result

        values_before = [
          {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
          {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
        ]
        values_after = [
          {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
          {privilege_code: "max", value: 60, plan_value: 50, source: "contract"}
        ]
        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract, "contract_entitlement.updated", after_commit: true,
          activity_object: {
            lago_contract_id: contract.id,
            feature_code: "seats",
            source: "plan",
            values: values_after
          },
          changes: {"values" => [values_before, values_after]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).once
      end

      it "locks the catalog plan so that its writes wait for the logs" do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        allow(Utils::KafkaProducer).to receive(:produce_async)
        queries = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { queries << it.payload[:sql] }

        result

        ActiveSupport::Notifications.unsubscribe(subscriber)
        expect(queries).to include(a_string_matching(/FROM "catalog_plans".*FOR SHARE/m))
      end

      context "when activity logs cannot be sent" do
        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(false)
          # Without an endpoint, no webhook needs the entitlements before the write either.
          organization.webhook_endpoints.destroy_all
        end

        it "logs nothing and reads the contract entitlements only before and after the write, for the limits" do
          allow(Entitlement::SubscriptionEntitlement).to receive(:for_contract).and_call_original

          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(Entitlement::SubscriptionEntitlement).to have_received(:for_contract).twice
        end
      end

      context "when the write changes nothing on a feature with a removed plan value" do
        let(:entitlements_params) { {"seats" => {"max" => 50}} }

        before { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_sso) }

        it "logs nothing and sends no webhook" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end

      context "when the same write runs again" do
        before { described_class.call(contract:, entitlements_params:) }

        it "logs nothing" do
          expect { result }.not_to change(Entitlement::EntitlementValue, :count)

          expect(Utils::ActivityLog).to have_received(:produce).once
        end
      end

      context "with several changed features" do
        let(:entitlements_params) { {"seats" => {"max" => 60}, "storage" => {"limit" => 10}} }

        it "logs each one, newest first as the contract read lists them" do
          result

          expect(Utils::ActivityLog).to have_received(:produce)
            .with(contract, "contract_entitlement.created", hash_including(activity_object: hash_including(feature_code: "storage")))
            .ordered
          expect(Utils::ActivityLog).to have_received(:produce)
            .with(contract, "contract_entitlement.updated", hash_including(activity_object: hash_including(feature_code: "seats")))
            .ordered
          expect(Utils::ActivityLog).to have_received(:produce).twice
        end
      end

      context "with an empty body" do
        let(:entitlements_params) { {} }

        it "reads the contract entitlements once and logs nothing" do
          allow(Entitlement::SubscriptionEntitlement).to receive(:for_contract).and_call_original

          expect(result).to be_success
          expect(Entitlement::SubscriptionEntitlement).to have_received(:for_contract).once
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end

      context "when the write fails after the logs are built" do
        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(true)
          allow(Utils::KafkaProducer).to receive(:produce_async)
          allow(Utils::ActivityLog).to receive(:produce_after_commit).and_wrap_original do |original, *args, **kwargs|
            original.call(*args, **kwargs)
            raise ActiveRecord::RecordInvalid, contract
          end
        end

        it "rolls back and sends no log" do
          expect(result).not_to be_success
          expect(contract.entitlements.reload).to be_empty
          expect(Utils::ActivityLog).to have_received(:produce).once
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
        end
      end
    end

    it "sends no webhook without the entitlement_events feature flag" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)

      expect(organization.webhook_endpoints).to exist
      expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
    end

    context "with the contract_entitlement webhooks" do
      let(:bulk_pushes) { [] }
      let(:catalog_plan_locks) { [] }
      let(:api) { create(:feature, organization:, code: "api") }
      let(:api_calls) { create(:privilege, organization:, feature: api, code: "calls", value_type: "integer") }

      # The organization factory also creates a webhook endpoint.
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      # The SQL of the call that locks the catalog plan row, and its bulk pushes of jobs.
      def call_and_watch
        lock_watcher = lambda do |*, payload|
          catalog_plan_locks << payload[:sql] if payload[:sql].match?(/FROM "catalog_plans".* FOR (NO KEY )?UPDATE/)
        end
        push_watcher = ->(*, payload) { bulk_pushes << payload[:jobs].size }

        ActiveSupport::Notifications.subscribed(lock_watcher, "sql.active_record") do
          ActiveSupport::Notifications.subscribed(push_watcher, "enqueue_all.active_job") { result }
        end
      end

      def sent_webhooks
        ActiveJob::Base.queue_adapter.enqueued_jobs
          .select { it[:job] == SendWebhookJob }
          .map { ActiveJob::Arguments.deserialize(it[:args]) }
      end

      it "sends contract_entitlement.updated after commit with the entitlement as it now applies" do
        expect { call_and_watch }.to have_enqueued_job_after_commit(SendWebhookJob).with(
          "contract_entitlement.updated",
          contract,
          {
            contract_entitlement: {
              lago_contract_id: contract.id,
              feature_code: "seats",
              source: "plan",
              values: [
                {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
                {privilege_code: "max", value: 60, plan_value: 50, source: "contract"}
              ]
            }
          }
        )
        expect(SendWebhookJob).to have_been_enqueued.once
        expect(catalog_plan_locks).to be_empty
      end

      context "with an added, a changed and a removed entitlement" do
        let(:entitlements_params) { {"seats" => {"max" => 50}, "storage" => {"limit" => 10}, "api" => {"calls" => 200}} }

        before do
          api_entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: api)
          create(:entitlement_value, organization:, entitlement: api_entitlement, privilege: api_calls, value: "100")

          # No contract PATCH removes a feature: a removal written with the override stands for a later remover.
          allow(Entitlement::ContractEntitlementCoreUpdateService).to receive(:call!).and_wrap_original do |original, **kwargs|
            original.call(**kwargs).tap do
              create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats) if kwargs[:feature] == seats
            end
          end
        end

        it "sends one webhook per changed entitlement in one bulk push, newest first" do
          call_and_watch

          expect(sent_webhooks).to eq(
            [
              [
                "contract_entitlement.created", contract,
                {
                  contract_entitlement: {
                    lago_contract_id: contract.id, feature_code: "storage", source: "contract",
                    values: [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
                  }
                }
              ],
              [
                "contract_entitlement.updated", contract,
                {
                  contract_entitlement: {
                    lago_contract_id: contract.id, feature_code: "api", source: "plan",
                    values: [{privilege_code: "calls", value: 200, plan_value: 100, source: "contract"}]
                  }
                }
              ],
              [
                "contract_entitlement.deleted", contract,
                {
                  # The entitlement as it applied before the write.
                  contract_entitlement: {
                    lago_contract_id: contract.id, feature_code: "seats", source: "plan",
                    values: [
                      {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
                      {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
                    ]
                  }
                }
              ]
            ]
          )
          expect(bulk_pushes).to eq([3])
          expect(catalog_plan_locks).to be_empty
        end
      end

      context "when the same write runs again" do
        before { described_class.call(contract:, entitlements_params:) }

        it "sends nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result).to be_success
        end
      end

      context "when the value equals the catalog plan value without an override" do
        let(:entitlements_params) { {"seats" => {"max" => 50}} }

        it "sends nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result).to be_success
        end
      end

      context "without a webhook endpoint" do
        before { organization.webhook_endpoints.destroy_all }

        it "writes the override, sends nothing and takes no lock on the catalog plan" do
          expect { call_and_watch }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
          expect(catalog_plan_locks).to be_empty
          expect(bulk_pushes).to be_empty
        end
      end

      context "with a failed write" do
        let(:entitlements_params) { {"storage" => {"limit" => 10}, "unknown" => {"max" => 1}} }

        it "sends nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
          expect(result.error.error_code).to eq("feature_not_found")
        end
      end
    end

    context "with the entitlement limits" do
      let(:plan_feature_count) { 0 }
      let(:body_feature_count) { 0 }
      let(:extra_plan_value_count) { 0 }
      let(:extra_privilege_count) { 0 }
      let(:body_value_count) { 0 }
      # Bulk features: the first plan_feature_count are granted by the catalog plan, the others are added by the body.
      let(:bulk_features) { bulk_create_features(organization, plan_feature_count + body_feature_count) }
      let(:body_feature_codes) { bulk_features.keys.drop(plan_feature_count) }
      # More integer privileges on seats, which the catalog plan sets max and sso of: the first extra_plan_value_count
      # get a catalog plan value, the next body_value_count are set by the body.
      let(:extra_privileges) { create_list(:privilege, extra_privilege_count, organization:, feature: seats, value_type: "integer") }
      let(:seats_params) do
        extra_privileges.drop(extra_plan_value_count).first(body_value_count).to_h { [it.code, 1] }
      end
      let(:entitlements_params) do
        params = body_feature_codes.index_with { {} }
        (body_value_count > 0) ? params.merge("seats" => seats_params) : params
      end

      # rubocop:disable Rails/SkipsModelValidations
      before do
        now = Time.current
        rows = bulk_features.values.first(plan_feature_count).map do |feature_id|
          {organization_id: organization.id, catalog_plan_id: catalog_plan.id, entitlement_feature_id: feature_id, created_at: now, updated_at: now}
        end
        Entitlement::Entitlement.insert_all!(rows) if rows.any?

        value_rows = extra_privileges.first(extra_plan_value_count).map do |privilege|
          {
            organization_id: organization.id, entitlement_entitlement_id: plan_entitlement.id,
            entitlement_privilege_id: privilege.id, value: "1", created_at: now, updated_at: now
          }
        end
        Entitlement::EntitlementValue.insert_all!(value_rows) if value_rows.any?
      end
      # rubocop:enable Rails/SkipsModelValidations

      shared_examples "a refused write" do
        it "writes nothing" do
          expect { result }
            .to not_change(Entitlement::Entitlement.with_discarded, :count)
            .and not_change(Entitlement::EntitlementValue.with_discarded, :count)
            .and not_change(Entitlement::SubscriptionFeatureRemoval, :count)

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.entitlements).to be_nil
          expect(result.failed_field).to be_nil
        end
      end

      context "with 200 entitlements after the write" do
        let(:plan_feature_count) { 198 } # 198 bulk features and seats on the catalog plan
        let(:body_feature_count) { 1 }

        it "accepts them" do
          expect(result).to be_success
          expect(result.entitlements.size).to eq(200) # 198 bulk and seats on the catalog plan, 1 in the body
        end
      end

      context "with 201 entitlements after the write" do
        let(:plan_feature_count) { 198 }
        let(:body_feature_count) { 2 } # 198 + seats + 2

        it_behaves_like "a refused write"

        it "returns too_many_entitlements on base" do
          expect(result.error.messages).to eq(base: ["too_many_entitlements"])
          expect(result.error.meta).to eq(base: {max_items: 200})
        end
      end

      context "with 50 values on a feature after the write" do
        let(:extra_privilege_count) { 49 }
        let(:body_value_count) { 48 } # max and sso of the catalog plan, plus 48

        it "accepts them" do
          expect(result).to be_success
          expect(effective_values("seats").size).to eq(50)
        end
      end

      context "with 51 values on a feature after the write, one of them a plan value removed from the contract" do
        let(:extra_privilege_count) { 49 }
        let(:body_value_count) { 49 } # max and sso of the catalog plan, plus 49, minus sso removed

        before { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_sso) }

        it "accepts them, as the removed value does not count" do
          expect(result).to be_success
          expect(effective_values("seats").size).to eq(50)
          expect(result.entitlements.find { it.code == "seats" }.removed_privileges.map(&:code)).to eq(["sso"])
        end
      end

      context "with 51 values on a feature after the write" do
        let(:extra_privilege_count) { 49 }
        let(:body_value_count) { 49 } # max and sso of the catalog plan, plus 49

        it_behaves_like "a refused write"

        it "returns too_many_values on the entitlement" do
          expect(result.error.messages).to eq("entitlements.seats": ["too_many_values"])
          expect(result.error.codes).to eq("entitlements.seats": ["too_many_values"])
          expect(result.error.meta).to eq("entitlements.seats": {max_items: 50})
        end
      end

      context "with both limits crossed" do
        let(:plan_feature_count) { 198 }
        let(:body_feature_count) { 2 } # 198 + seats + 2
        let(:extra_privilege_count) { 49 }
        let(:body_value_count) { 49 }

        it_behaves_like "a refused write"

        it "returns both errors" do
          expect(result.error.messages).to eq(base: ["too_many_entitlements"], "entitlements.seats": ["too_many_values"])
          expect(result.error.meta).to eq(base: {max_items: 200}, "entitlements.seats": {max_items: 50})
        end
      end

      context "with a contract already over the entitlement limit" do
        let(:plan_feature_count) { 200 } # 201 with seats

        context "when the write changes a value of an existing feature" do
          let(:entitlements_params) { {"seats" => {"max" => 60}} }

          it "accepts it" do
            expect(result).to be_success
            expect(result.entitlements.size).to eq(201)
            expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
          end
        end

        context "when the value equals the catalog plan value" do
          let(:entitlements_params) { {"seats" => {"max" => 50}} }

          it "accepts it" do
            expect(result).to be_success
            expect(result.entitlements.size).to eq(201)
          end
        end

        context "when the write adds a feature" do
          let(:entitlements_params) { {"storage" => {"limit" => 10}} }

          it_behaves_like "a refused write"

          it "returns too_many_entitlements on base" do
            expect(result.error.messages).to eq(base: ["too_many_entitlements"])
          end
        end

        context "when the write grants back a feature removed from the contract" do
          let(:entitlements_params) { {"seats" => {"max" => 60}} }

          before { create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats) }

          it_behaves_like "a refused write"

          it "counts it as an added entitlement" do
            expect(result.error.messages).to eq(base: ["too_many_entitlements"])
            expect(Entitlement::SubscriptionFeatureRemoval.where(contract:).sole).not_to be_discarded
          end
        end
      end

      context "with a feature already over the value limit" do
        let(:extra_privilege_count) { 50 }
        let(:extra_plan_value_count) { 49 } # 51 values with max and sso

        context "when the write changes one of its values" do
          let(:entitlements_params) { {"seats" => {"max" => 60}} }

          it "accepts it" do
            expect(result).to be_success
            expect(effective_values("seats").size).to eq(51)
          end
        end

        context "when the write adds a value" do
          let(:body_value_count) { 1 }

          it_behaves_like "a refused write"

          it "returns too_many_values on the entitlement" do
            expect(result.error.messages).to eq("entitlements.seats": ["too_many_values"])
          end
        end

        context "when the write touches another feature" do
          let(:entitlements_params) { {"storage" => {"limit" => 10}} }

          it "accepts it" do
            expect(result).to be_success
            expect(effective_values("seats").size).to eq(51)
          end
        end
      end

      context "with a contract without a catalog plan" do
        let(:contract) { create(:contract, organization:, customer:, catalog_plan: nil) }

        # rubocop:disable Rails/SkipsModelValidations
        before do
          now = Time.current
          rows = bulk_create_features(organization, 200).values.map do |feature_id|
            {organization_id: organization.id, contract_id: contract.id, entitlement_feature_id: feature_id, created_at: now, updated_at: now}
          end
          Entitlement::Entitlement.insert_all!(rows)
        end
        # rubocop:enable Rails/SkipsModelValidations

        context "when the write adds a 201st feature" do
          let(:entitlements_params) { {"storage" => {"limit" => 10}} }

          it_behaves_like "a refused write"

          it "returns too_many_entitlements on base" do
            expect(result.error.messages).to eq(base: ["too_many_entitlements"])
          end
        end
      end

      context "with the entitlement_events feature flag" do
        let(:plan_feature_count) { 198 }
        let(:body_feature_count) { 2 } # 198 + seats + 2

        before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

        it "sends no webhook and no activity log for a refused write" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.messages).to eq(base: ["too_many_entitlements"])
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end
    end

    context "with an existing override" do
      let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: seats) }

      before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "70") }

      it "updates it and keeps the other values" do
        expect(result).to be_success

        expect(contract_entitlement.values.reload.map(&:value)).to eq(["60"])
        expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
      end

      context "when the value equals the catalog plan value" do
        let(:entitlements_params) { {"seats" => {"max" => 50}} }

        it "drops the override and leaves no empty contract entitlement" do
          expect(result).to be_success

          expect(contract_entitlement.values.reload).to be_empty
          expect(contract.entitlements.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end

        context "with the entitlement_events feature flag" do
          before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

          it "logs it as updated, back to the catalog plan value" do
            result

            values_before = [
              {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
              {privilege_code: "max", value: 70, plan_value: 50, source: "contract"}
            ]
            values_after = [
              {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
              {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
            ]
            expect(Utils::ActivityLog).to have_received(:produce).with(
              contract, "contract_entitlement.updated", after_commit: true,
              activity_object: hash_including(feature_code: "seats", values: values_after),
              changes: {"values" => [values_before, values_after]}
            ).once
          end
        end

        context "when the override has another value" do
          before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_sso, value: "false") }

          it "keeps the contract entitlement with that value" do
            expect(result).to be_success

            expect(contract.entitlements.reload).to eq([contract_entitlement])
            expect(contract_entitlement.values.reload.map(&:value)).to eq(["false"])
            expect(effective_values("seats")).to eq("max" => 50, "sso" => false)
          end
        end
      end

      context "when every value equals the catalog plan values" do
        let(:entitlements_params) { {"seats" => {"max" => 50, "sso" => true}} }

        it "drops the contract entitlement" do
          expect(result).to be_success

          expect(contract.entitlements.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end

        context "when the override also sets a privilege that the body does not name" do
          before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_tier, value: "gold") }

          it "keeps that override and drops the others" do
            expect(result).to be_success

            expect(contract.entitlements.reload).to eq([contract_entitlement])
            expect(contract_entitlement.values.reload.map { [it.privilege.code, it.value] }).to eq([["tier", "gold"]])
            expect(effective_values("seats")).to eq("max" => 50, "sso" => true, "tier" => "gold")
          end
        end
      end
    end

    context "when the value equals the catalog plan value without an override" do
      let(:entitlements_params) { {"seats" => {"max" => 50}} }

      it "stores nothing" do
        expect(result).to be_success

        expect(contract.entitlements.reload).to be_empty
        expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
      end

      context "with the entitlement_events feature flag" do
        before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

        it "logs nothing" do
          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end
    end

    context "with pinned: true" do
      subject(:result) { described_class.call(contract:, entitlements_params:, pinned: true) }

      let(:entitlements_params) { {"seats" => {"max" => 50}} }

      it "stores the value equal to the catalog plan value as a contract value" do
        expect(result).to be_success

        expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to eq([["max", "50"]])
        max = result.entitlements.sole.privileges.find { it.code == "max" }
        expect([max.subscription_value, max.plan_value]).to eq(%w[50 50])
      end

      it "keeps the pinned value when the catalog plan value changes" do
        result
        plan_entitlement.values.find_by(privilege: seats_max).update!(value: "70")

        max = Entitlement::SubscriptionEntitlement.for_contract(contract).sole.privileges.find { it.code == "max" }
        expect([max.subscription_value, max.plan_value]).to eq(%w[50 70])
        expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
      end

      context "with an existing override" do
        let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: seats) }
        let(:override_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "70") }

        before { override_value }

        it "sets it to the catalog plan value instead of dropping it" do
          expect(result).to be_success

          expect(contract.entitlements.reload).to eq([contract_entitlement])
          expect(contract_entitlement.values.reload.map { [it.id, it.value] }).to eq([[override_value.id, "50"]])
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end

      context "when every value equals the catalog plan values and the feature was removed" do
        let(:entitlements_params) { {"seats" => {"max" => 50, "sso" => true}} }

        before { create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats) }

        it "pins every value and grants the feature back" do
          expect(result).to be_success

          expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to contain_exactly(["max", "50"], ["sso", "true"])
          expect(contract.entitlement_removals.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end

      context "with the entitlement_events feature flag" do
        # The organization factory also creates a webhook endpoint.
        before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

        it "sends one contract_entitlement.updated and one activity log, as the source moves to the contract" do
          values_before = [
            {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
            {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
          ]
          values_after = [
            {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
            {privilege_code: "max", value: 50, plan_value: 50, source: "contract"}
          ]
          contract_entitlement = {lago_contract_id: contract.id, feature_code: "seats", source: "plan", values: values_after}

          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob)
            .with("contract_entitlement.updated", contract, {contract_entitlement:})
          expect(SendWebhookJob).to have_been_enqueued.once
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.updated", after_commit: true,
            activity_object: contract_entitlement,
            changes: {"values" => [values_before, values_after]}
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).once
        end

        context "when the same pin runs again" do
          before { described_class.call(contract:, entitlements_params:, pinned: true) }

          it "writes nothing and sends nothing" do
            expect { result }.not_to have_enqueued_job(SendWebhookJob)

            expect(result).to be_success
            expect(Entitlement::EntitlementValue.where(entitlement: contract.entitlements).count).to eq(1)
            expect(Utils::ActivityLog).to have_received(:produce).once
          end
        end
      end

      context "with pinned: false" do
        subject(:result) { described_class.call(contract:, entitlements_params:, pinned: false) }

        it "stores nothing" do
          expect(result).to be_success

          expect(contract.entitlements.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end
    end

    context "with require_applied_features: true" do
      subject(:result) { described_class.call(contract:, entitlements_params:, require_applied_features: true) }

      let(:entitlements_params) { {"seats" => {"max" => 60}, "storage" => {"limit" => 20}} }

      # The organization factory also creates a webhook endpoint.
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      context "when every feature applies to the contract" do
        before do
          storage_entitlement = create(:entitlement, :contract, organization:, contract:, feature: storage)
          create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: storage_limit, value: "10")
        end

        it "writes every value" do
          expect(result).to be_success

          expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
          expect(effective_values("storage")).to eq("limit" => 20)
        end
      end

      context "when a feature was never granted to the contract" do
        it "fails with a feature not found, writes no value and sends no webhook" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("feature")
          expect(contract.entitlements.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end

      context "when a feature was removed for the contract" do
        let(:entitlements_params) { {"seats" => {"max" => 60}} }

        before { Entitlement::ContractFeatureRemoveService.call!(contract:, feature_code: "seats") }

        it "fails with a feature not found and keeps the removal" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("feature")
          expect(contract.entitlements.reload).to be_empty
          expect(contract.entitlement_removals.reload.map(&:feature)).to eq([seats])
          expect(effective_values("seats")).to be_nil
        end
      end
    end

    context "with require_unapplied_features: true" do
      subject(:result) do
        described_class.call(contract:, entitlements_params:, pinned: true, require_unapplied_features: true)
      end

      # The organization factory also creates a webhook endpoint.
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      context "when the feature does not apply to the contract" do
        let(:entitlements_params) { {"storage" => {"limit" => 20}} }

        it "grants it with the contract as source" do
          expect(result).to be_success

          expect(contract.entitlements.sole.feature).to eq(storage)
          granted = result.entitlements.find { it.code == "storage" }
          expect([granted.plan_entitlement_id, granted.sub_entitlement_id]).to eq([nil, contract.entitlements.sole.id])
          expect(effective_values("storage")).to eq("limit" => 20)
        end
      end

      context "when a plan feature was removed for the contract" do
        let(:entitlements_params) { {"seats" => {}} }

        before { Entitlement::ContractFeatureRemoveService.call!(contract:, feature_code: "seats") }

        it "grants it back with the plan values" do
          expect(result).to be_success

          expect(contract.entitlement_removals.reload).to be_empty
          expect(contract.entitlements.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end

      context "when a plan feature applies to the contract" do
        let(:entitlements_params) { {"seats" => {"max" => 60}} }

        it "fails with value_already_exist on feature, writes no value and sends no webhook" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(feature: ["value_already_exist"])
          expect(contract.entitlements.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end

      context "with a map of a feature that applies and one that does not" do
        let(:entitlements_params) { {"storage" => {"limit" => 20}, "seats" => {"max" => 60}} }

        it "fails with value_already_exist on feature and grants neither" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(feature: ["value_already_exist"])
          expect(contract.entitlements.reload).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end

      context "with require_applied_features: true too" do
        subject(:result) do
          described_class.call(contract:, entitlements_params:, require_applied_features: true, require_unapplied_features: true)
        end

        let(:entitlements_params) { {"storage" => {"limit" => 20}} }

        it "raises an ArgumentError" do
          expect { result }.to raise_error(ArgumentError, /exclude each other/)
        end
      end

      context "when only a contract row grants the feature" do
        let(:entitlements_params) { {"storage" => {"limit" => 20}} }

        before do
          storage_entitlement = create(:entitlement, :contract, organization:, contract:, feature: storage)
          create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: storage_limit, value: "10")
        end

        it "fails with value_already_exist on feature and keeps the contract value" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(feature: ["value_already_exist"])
          expect(effective_values("storage")).to eq("limit" => 10)
        end
      end

      context "with an empty entitlements map" do
        let(:entitlements_params) { {} }

        it "checks nothing and writes nothing" do
          expect(result).to be_success

          expect(contract.entitlements.reload).to be_empty
          expect(result.entitlements.map(&:code)).to eq(%w[seats])
        end
      end
    end

    context "with an empty privilege map for a feature of the catalog plan" do
      let(:entitlements_params) { {"seats" => {}} }

      it "stores nothing" do
        expect(result).to be_success

        expect(contract.entitlements.reload).to be_empty
        expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
      end
    end

    context "with an empty privilege map for a feature that only the contract grants" do
      let(:entitlements_params) { {"storage" => {}} }

      it "grants the feature without values" do
        expect(result).to be_success

        expect(contract.entitlements.sole.feature).to eq(storage)
        expect(effective_values("storage")).to eq({})
      end
    end

    context "with a feature that only the contract grants" do
      let(:entitlements_params) { {"storage" => {"limit" => 10}} }

      it "adds it to the contract" do
        expect(result).to be_success

        expect(contract.entitlements.sole.feature).to eq(storage)
        expect(effective_values("storage")).to eq("limit" => 10)
        expect(result.entitlements.map(&:code)).to eq(%w[storage seats])
      end

      context "with the entitlement_events feature flag" do
        before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

        it "logs it as created" do
          result

          values = [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.created", after_commit: true,
            activity_object: hash_including(feature_code: "storage", source: "contract", values:),
            changes: {"values" => [nil, values]}
          ).once
        end
      end
    end

    context "with a feature removed from the contract" do
      before { create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats) }

      it "grants it back with the new value" do
        expect(result).to be_success

        expect(contract.entitlement_removals.reload).to be_empty
        expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
      end

      context "with the entitlement_events feature flag" do
        before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

        # The removed feature was not in the contract read, so granting it back creates it there, from the plan.
        it "logs it as created" do
          result

          values = [
            {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
            {privilege_code: "max", value: 60, plan_value: 50, source: "contract"}
          ]
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.created", after_commit: true,
            activity_object: hash_including(feature_code: "seats", source: "plan", values:),
            changes: {"values" => [nil, values]}
          ).once
        end
      end
    end

    context "with a contract without a catalog plan" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan: nil) }

      it "adds the feature to the contract" do
        expect(result).to be_success

        expect(effective_values("seats")).to eq("max" => 60)
      end
    end

    context "with a pending contract" do
      let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }

      it "stores the override" do
        expect(result).to be_success
        expect(effective_values("seats")).to eq("max" => 60, "sso" => true)
      end
    end

    %i[terminated canceled].each do |status|
      context "with a #{status} contract" do
        let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }

        it "refuses the write" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(base: ["contract_not_editable"])
          expect(result.failed_field).to be_nil
          expect(contract.entitlements.reload).to be_empty
        end
      end
    end

    context "when the contract is terminated after it was loaded" do
      before do
        contract
        Contract.where(id: contract.id).update_all(status: "terminated", terminated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      end

      it "refuses the write on the status read under the lock" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq(base: ["contract_not_editable"])
        expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
      end
    end

    context "without a contract" do
      let(:contract) { nil }

      it "returns a not found failure" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("contract_not_found")
      end
    end

    context "with an unknown feature" do
      let(:entitlements_params) { {"storage" => {"limit" => 10}, "unknown" => {"max" => 1}} }

      it "fails on the entry and rolls back" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("feature_not_found")
        expect(result.failed_field).to eq(:"entitlements.unknown")
        expect(contract.entitlements.reload).to be_empty
      end
    end

    context "with a null feature value" do
      let(:entitlements_params) { {"storage" => {"limit" => 10}, "seats" => nil} }

      it "fails on the feature entry and rolls back" do
        expect(result).not_to be_success
        expect(result.error.codes).to eq("entitlements.seats": ["value_is_invalid"])
        expect(result.failed_field).to be_nil
        expect(contract.entitlements.reload).to be_empty
      end
    end

    ["", false, []].each do |blank_value|
      context "with a blank feature value (#{blank_value.inspect})" do
        let(:entitlements_params) { {"storage" => {"limit" => 10}, "seats" => blank_value} }

        it "fails on the feature entry and rolls back" do
          expect(result).not_to be_success
          expect(result.error.codes).to eq("entitlements.seats": ["value_is_invalid"])
          expect(contract.entitlements.reload).to be_empty
        end
      end
    end

    context "with an unknown feature whose value is null" do
      let(:entitlements_params) { {"unknown" => nil} }

      it "fails on the unknown feature" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("feature_not_found")
        expect(result.failed_field).to eq(:"entitlements.unknown")
      end
    end

    context "with an unknown feature whose value is not a map" do
      let(:entitlements_params) { {"unknown" => [1]} }

      it "fails on the unknown feature" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("feature_not_found")
        expect(result.failed_field).to eq(:"entitlements.unknown")
      end
    end

    context "with an unknown privilege" do
      let(:entitlements_params) { {"seats" => {"max" => 60, "unknown" => 1}} }

      it "fails on the entry" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("privilege_not_found")
        expect(result.failed_field).to eq(:"entitlements.seats.unknown")
        expect(contract.entitlements.reload).to be_empty
      end
    end

    context "with an invalid value" do
      let(:entitlements_params) { {"seats" => {"max" => "many"}} }

      it "fails on the path of the entry" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq(max_privilege_value: ["value_is_invalid"])
        expect(result.error.codes).to eq("entitlements.seats.max": ["value_is_invalid"])
        expect(result.failed_field).to be_nil
      end
    end

    context "with a feature value that is not a map" do
      let(:entitlements_params) { {"seats" => [60]} }

      it "fails on the feature entry" do
        expect(result).not_to be_success
        expect(result.error.codes).to eq("entitlements.seats": ["value_is_invalid"])
        expect(result.failed_field).to be_nil
        expect(contract.entitlements.reload).to be_empty
      end
    end

    context "with a privilege value that is not a scalar" do
      let(:entitlements_params) { {"seats" => {"max" => [60]}} }

      it "fails on the privilege entry before comparing it with the plan value" do
        expect(result).not_to be_success
        expect(result.error.codes).to eq("entitlements.seats.max": ["value_is_invalid"])
        expect(result.failed_field).to be_nil
        expect(contract.entitlements.reload).to be_empty
      end
    end

    context "with a value outside the select options" do
      let(:entitlements_params) { {"seats" => {"tier" => "bronze"}} }

      it "fails with the allowed values" do
        expect(result).not_to be_success
        expect(result.error.codes).to eq("entitlements.seats.tier": ["value_not_in_select_options"])
        expect(result.error.meta).to eq("entitlements.seats.tier": {allowed_values: %w[gold silver]})
      end
    end

    context "with a null value" do
      let(:entitlements_params) { {"seats" => {"max" => nil}} }

      it "fails on the path of the entry" do
        expect(result).not_to be_success
        expect(result.error.codes).to eq("entitlements.seats.max": ["value_is_mandatory"])
        expect(result.failed_field).to be_nil
      end
    end

    context "when the body leaves out a privilege that the contract overrides" do
      let(:entitlements_params) { {"seats" => {"max" => 60}} }

      before { described_class.call(contract:, entitlements_params: {"seats" => {"sso" => false}}) }

      it "keeps the override, as a merge" do
        expect(result).to be_success
        expect(effective_values("seats")).to eq("max" => 60, "sso" => false)
        expect(Entitlement::SubscriptionFeatureRemoval.where(contract:)).to be_empty
      end

      it "locks the features of the input after the catalog plan and before reading their entitlements" do
        queries = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { queries << it.payload[:sql] }

        result

        ActiveSupport::Notifications.unsubscribe(subscriber)
        plan_lock = queries.index { it.match?(/FROM "catalog_plans".*FOR SHARE/m) }
        feature_lock = queries.index { it.match?(/FROM "entitlement_features".*FOR SHARE/m) }
        entitlements_read = queries.index { it.match?(/FROM "entitlement_entitlements"/) }
        expect([plan_lock, feature_lock, entitlements_read]).to all(be_present)
        expect(plan_lock).to be < feature_lock
        expect(feature_lock).to be < entitlements_read
      end
    end

    context "with partial: false" do
      subject(:result) { described_class.call(contract:, entitlements_params:, partial: false) }

      let(:removals) { Entitlement::SubscriptionFeatureRemoval.where(contract:) }

      it "takes exactly the values sent and removes the plan privilege left out" do
        expect(result).to be_success

        expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to eq([["max", "60"]])
        expect(removals.map { [it.entitlement_privilege_id, it.entitlement_feature_id] }).to eq([[seats_sso.id, nil]])
        expect(effective_values("seats")).to eq("max" => 60)
        expect(result.entitlements.map(&:code)).to eq(["seats"])
        expect(result.entitlements.sole.privileges.map { [it.code, it.value, it.plan_value] }).to eq([["max", "60", "50"]])
      end

      it "locks the features of the input after the catalog plan and before reading their entitlements" do
        queries = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { queries << it.payload[:sql] }

        result

        ActiveSupport::Notifications.unsubscribe(subscriber)
        plan_lock = queries.index { it.match?(/FROM "catalog_plans".*FOR SHARE/m) }
        feature_lock = queries.index { it.match?(/FROM "entitlement_features".*FOR SHARE/m) }
        entitlements_read = queries.index { it.match?(/FROM "entitlement_entitlements"/) }
        expect([plan_lock, feature_lock, entitlements_read]).to all(be_present)
        expect(plan_lock).to be < feature_lock
        expect(feature_lock).to be < entitlements_read
      end

      context "when the contract already overrides the left-out privilege" do
        before { described_class.call(contract:, entitlements_params: {"seats" => {"sso" => false}}) }

        it "discards the override and stores one removal" do
          expect(result).to be_success

          expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to eq([["max", "60"]])
          expect(removals.map(&:entitlement_privilege_id)).to eq([seats_sso.id])
          expect(effective_values("seats")).to eq("max" => 60)
        end
      end

      context "when the input equals the catalog plan values" do
        let(:entitlements_params) { {"seats" => {"max" => 50, "sso" => true}} }

        before { described_class.call(contract:, entitlements_params: {"seats" => {"max" => 60, "sso" => false}}) }

        it "restores the plan default" do
          expect(result).to be_success

          expect(contract.entitlements.reload).to be_empty
          expect(removals).to be_empty
          expect(effective_values("seats")).to eq("max" => 50, "sso" => true)
        end
      end

      context "with a feature that the catalog plan does not grant" do
        let(:entitlements_params) { {"storage" => {"limit" => 10}} }

        before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

        it "creates it with the values sent and sends one created event" do
          values = [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
          contract_entitlement = {lago_contract_id: contract.id, feature_code: "storage", source: "contract", values:}

          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob)
            .with("contract_entitlement.created", contract, {contract_entitlement:})
          expect(SendWebhookJob).to have_been_enqueued.once
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.created", after_commit: true,
            activity_object: contract_entitlement,
            changes: {"values" => [nil, values]}
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).once
          expect(effective_values("storage")).to eq("limit" => 10)
        end
      end

      context "with a feature removed from the contract" do
        before do
          create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats)
          organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"])
        end

        # sso (created after max) is the plan value left out, so it shows removed, newest first.
        it "grants it back with the values sent only and sends one created event" do
          values = [
            {privilege_code: "sso", value: nil, plan_value: true, source: "contract"},
            {privilege_code: "max", value: 60, plan_value: 50, source: "contract"}
          ]
          contract_entitlement = {lago_contract_id: contract.id, feature_code: "seats", source: "plan", values:}

          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob)
            .with("contract_entitlement.created", contract, {contract_entitlement:})
          expect(SendWebhookJob).to have_been_enqueued.once
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.created", after_commit: true,
            activity_object: contract_entitlement, changes: {"values" => [nil, values]}
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).once
          expect(removals.map { [it.entitlement_feature_id, it.entitlement_privilege_id] }).to eq([[nil, seats_sso.id]])
        end
      end

      context "with the entitlement_events feature flag" do
        let(:entitlements_params) { {"seats" => {"max" => 50}} }

        before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

        it "sends one updated event for the removal of the left-out privilege" do
          values_before = [
            {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
            {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
          ]
          # sso, left out of the body, is removed: it keeps its place with its plan value and a null value.
          values_after = [
            {privilege_code: "sso", value: nil, plan_value: true, source: "contract"},
            {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
          ]
          contract_entitlement = {lago_contract_id: contract.id, feature_code: "seats", source: "plan", values: values_after}

          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob)
            .with("contract_entitlement.updated", contract, {contract_entitlement:})
          expect(SendWebhookJob).to have_been_enqueued.once
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.updated", after_commit: true,
            activity_object: contract_entitlement,
            changes: {"values" => [values_before, values_after]}
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).once
        end

        context "when the same input runs again" do
          before { described_class.call(contract:, entitlements_params:, partial: false) }

          # As a merge, the empty contract row of a value equal to the plan value is created then discarded again.
          it "changes no value or removal and sends nothing" do
            expect { result }
              .to not_change(Entitlement::Entitlement, :count)
              .and not_change(Entitlement::EntitlementValue.with_discarded, :count)
              .and not_change(Entitlement::SubscriptionFeatureRemoval.with_discarded, :count)
              .and not_have_enqueued_job(SendWebhookJob)

            expect(result).to be_success
            expect(Utils::ActivityLog).to have_received(:produce).once # the first call
          end
        end
      end

      context "with a privilege deleted before the call" do
        before do
          described_class.call(contract:, entitlements_params: {"seats" => {"sso" => false}})
          Entitlement::PrivilegeDestroyService.call!(privilege: seats_sso)
        end

        it "stores no removal for it" do
          expect(result).to be_success

          expect(Entitlement::SubscriptionFeatureRemoval.with_discarded.where(contract:)).to be_empty
          expect(effective_values("seats")).to eq("max" => 60)
        end
      end

      context "with a feature deleted before the call" do
        before { Entitlement::FeatureDestroyService.call!(feature: storage) }

        let(:entitlements_params) { {"seats" => {"max" => 60}, "storage" => {"limit" => 10}} }

        it "fails on the entry and rolls back" do
          expect(result).not_to be_success
          expect(result.error.error_code).to eq("feature_not_found")
          expect(result.failed_field).to eq(:"entitlements.storage")
          expect(contract.entitlements.reload).to be_empty
          expect(removals).to be_empty
        end
      end

      context "with a terminated contract" do
        let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }

        it "refuses the write" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(base: ["contract_not_editable"])
          expect(removals).to be_empty
        end
      end

      context "with more entitlements than the limit after the write" do
        let(:entitlements_params) { {"storage" => {"limit" => 10}} }

        before { stub_const("Entitlement::Concerns::EntitlementLimitsConcern::MAX_ENTITLEMENTS", 1) }

        it "returns too_many_entitlements on base" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(base: ["too_many_entitlements"])
          expect(contract.entitlements.reload).to be_empty
        end
      end

      context "with more values than the limit on a feature after the write" do
        let(:entitlements_params) { {"seats" => {"max" => 60, "sso" => false, "tier" => "gold"}} }

        before { stub_const("Entitlement::Concerns::EntitlementLimitsConcern::MAX_ENTITLEMENT_VALUES", 2) }

        it "returns too_many_values on the entitlement" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq("entitlements.seats": ["too_many_values"])
          expect(contract.entitlements.reload).to be_empty
        end
      end

      context "with an invalid value" do
        let(:entitlements_params) { {"seats" => {"max" => "many"}} }

        it "fails on the path of the entry" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(max_privilege_value: ["value_is_invalid"])
          expect(result.error.codes).to eq("entitlements.seats.max": ["value_is_invalid"])
          expect(removals).to be_empty
        end
      end

      context "with an unknown feature" do
        let(:entitlements_params) { {"seats" => {"max" => 60}, "unknown" => {"max" => 1}} }

        it "fails on the entry and rolls back" do
          expect(result).not_to be_success
          expect(result.error.error_code).to eq("feature_not_found")
          expect(result.failed_field).to eq(:"entitlements.unknown")
          expect(removals).to be_empty
        end
      end

      context "with an unknown privilege" do
        let(:entitlements_params) { {"seats" => {"max" => 60, "unknown" => 1}} }

        it "fails on the entry" do
          expect(result).not_to be_success
          expect(result.error.error_code).to eq("privilege_not_found")
          expect(result.failed_field).to eq(:"entitlements.seats.unknown")
          expect(removals).to be_empty
        end
      end

      context "without a contract" do
        let(:contract) { nil }

        it "returns a not found failure" do
          expect(result).not_to be_success
          expect(result.error.error_code).to eq("contract_not_found")
        end
      end
    end

    context "when a concurrent request creates the same entitlement" do
      before do
        # The concurrent request inserts its row after this one read the contract entitlements.
        allow(Entitlement::Entitlement).to receive(:create!).and_wrap_original do |original, **attributes|
          original.call(**attributes)
          original.call(**attributes)
        end
      end

      it "returns the validation error of a taken feature" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq(feature: ["value_already_exist"])
        expect(contract.entitlements.reload).to be_empty
      end
    end
  end
end
