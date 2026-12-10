# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementValueResetService do
  subject(:result) { described_class.call(contract:, feature_code:, privilege_code:) }

  # The organization factory also creates a webhook endpoint.
  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[entitlement_events]) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:seats) { create(:feature, organization:, code: "seats") }
  let_it_be(:seats_max) { create(:privilege, organization:, feature: seats, code: "max_admins", value_type: "integer") }
  let_it_be(:seats_sso) { create(:privilege, organization:, feature: seats, code: "sso", value_type: "boolean") }
  let_it_be(:storage) { create(:feature, organization:, code: "storage") }
  let_it_be(:storage_limit) { create(:privilege, organization:, feature: storage, code: "limit", value_type: "integer") }
  let_it_be(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }

  before_all do
    create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: seats_max, value: "3")
    create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: seats_sso, value: "true")
  end

  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature_code) { "seats" }
  let(:privilege_code) { "max_admins" }
  let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: seats) }

  # max_admins and sso both come from the plan once the contract value is dropped.
  let(:plan_render) do
    contract_render(source: "plan", values: [
      {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
      {privilege_code: "max_admins", value: 3, plan_value: 3, source: "plan"}
    ])
  end

  def render(entitlement)
    V2::ContractEntitlementSerializer.new(entitlement).serialize
  end

  def contract_render(**fields)
    {lago_contract_id: contract.id, feature_code: "seats", **fields}
  end

  def contract_entitlement_render
    render(Entitlement::SubscriptionEntitlement.for_contract_feature(contract, seats))
  end

  def sent_webhooks
    ActiveJob::Base.queue_adapter.enqueued_jobs
      .select { it[:job] == SendWebhookJob }
      .map { ActiveJob::Arguments.deserialize(it[:args]) }
  end

  def kept_contract_values
    Entitlement::EntitlementValue.joins(:entitlement).where(entitlement: {contract_id: contract.id}).map { [it.privilege.code, it.value] }
  end

  def removal_rows
    contract.entitlement_removals.reload.map { [it.entitlement_feature_id, it.entitlement_privilege_id] }
  end

  def expect_updated_events(before_render, after_render)
    expect(sent_webhooks).to eq([["contract_entitlement.updated", contract, {contract_entitlement: after_render}]])
    expect(Utils::ActivityLog).to have_received(:produce).with(
      contract, "contract_entitlement.updated", after_commit: true,
      activity_object: after_render,
      changes: {"values" => [before_render[:values], after_render[:values]]}
    ).once
    expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
  end

  def expect_no_event
    expect(sent_webhooks).to be_empty
    expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
  end

  shared_examples "a not found" do |resource|
    it "fails with a #{resource} not found, writes nothing and sends nothing" do
      values_before = kept_contract_values
      removals_before = removal_rows

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq(resource)
      expect(kept_contract_values).to eq(values_before)
      expect(removal_rows).to eq(removals_before)
      expect_no_event
    end
  end

  describe "#call" do
    context "with a pinned value over the plan value" do
      let(:contract_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "5") }
      let(:before_render) do
        contract_render(source: "plan", values: [
          {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
          {privilege_code: "max_admins", value: 5, plan_value: 3, source: "contract"}
        ])
      end

      before { contract_value }

      it "discards the value and its empty row, returns the plan value and sends one updated event" do
        expect(contract_entitlement_render).to eq(before_render)

        expect(result).to be_success
        expect(render(result.entitlement)).to eq(plan_render)
        expect(contract_value.reload).to be_discarded
        expect(contract_entitlement.reload).to be_discarded
        expect(removal_rows).to be_empty
        expect_updated_events(before_render, plan_render)
      end

      it "keeps the value of another contract of the same plan" do
        other_contract = create(:contract, organization:, customer:, catalog_plan:)
        other_entitlement = create(:entitlement, :contract, organization:, contract: other_contract, feature: seats)
        other_value = create(:entitlement_value, organization:, entitlement: other_entitlement, privilege: seats_max, value: "7")

        expect(result).to be_success
        expect(other_value.reload).not_to be_discarded
        expect(other_entitlement.reload).not_to be_discarded
      end

      context "when the value is already reset" do
        before { described_class.call!(contract:, feature_code:, privilege_code:) }

        it "fails with an entitlement_value not found and sends nothing more" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("entitlement_value")
          # The first reset only.
          expect(sent_webhooks.size).to eq(1)
          expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
        end
      end

      context "when the contract keeps another value of the feature" do
        before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_sso, value: "false") }

        it "keeps the contract row with that value" do
          expect(result).to be_success
          expect(contract_entitlement.reload).not_to be_discarded
          expect(kept_contract_values).to eq([["sso", "false"]])
          expect(render(result.entitlement)).to eq(contract_render(source: "plan", values: [
            {privilege_code: "sso", value: false, plan_value: true, source: "contract"},
            {privilege_code: "max_admins", value: 3, plan_value: 3, source: "plan"}
          ]))
        end
      end

      context "without a webhook endpoint" do
        before { organization.webhook_endpoints.destroy_all }

        it "logs the change and sends no webhook" do
          expect(result).to be_success
          expect(sent_webhooks).to be_empty
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.updated", after_commit: true,
            activity_object: plan_render,
            changes: {"values" => [before_render[:values], plan_render[:values]]}
          ).once
        end
      end

      context "without the entitlement_events feature flag" do
        before { organization.update!(feature_flags: []) }

        it "resets the value and sends nothing" do
          expect(result).to be_success
          expect(render(result.entitlement)).to eq(plan_render)
          expect(contract_value.reload).to be_discarded
          expect_no_event
        end
      end
    end

    context "with a pinned value equal to the plan value" do
      let(:contract_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "3") }

      before { contract_value }

      it "discards it, so the value follows the plan again" do
        before_render = contract_render(source: "plan", values: [
          {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
          {privilege_code: "max_admins", value: 3, plan_value: 3, source: "contract"}
        ])

        expect(result).to be_success
        expect(render(result.entitlement)).to eq(plan_render)
        expect(contract_value.reload).to be_discarded
        expect(contract_entitlement.reload).to be_discarded
        expect_updated_events(before_render, plan_render)
      end
    end

    context "with a removal of the plan value" do
      let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_max) }
      let(:other_contract_removal) { create(:subscription_feature_removal, :contract, organization:, privilege: seats_max) }
      let(:subscription_removal) { create(:subscription_feature_removal, organization:, privilege: seats_max) }
      let(:other_privilege_removal) { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_sso) }

      before do
        removal
        other_contract_removal
        subscription_removal
        other_privilege_removal
      end

      it "discards the removal of this contract and privilege only, returns the plan value and sends one updated event" do
        # sso stays removed by the contract, so it is listed with a null value before and after.
        sso_removed = {privilege_code: "sso", value: nil, plan_value: true, source: "contract"}
        before_render = contract_render(source: "plan", values: [
          sso_removed,
          {privilege_code: "max_admins", value: nil, plan_value: 3, source: "contract"}
        ])
        after_render = contract_render(source: "plan", values: [sso_removed, {privilege_code: "max_admins", value: 3, plan_value: 3, source: "plan"}])

        expect(result).to be_success
        expect(render(result.entitlement)).to eq(after_render)
        expect(removal.reload).to be_discarded
        expect(other_privilege_removal.reload).not_to be_discarded
        expect(other_contract_removal.reload).not_to be_discarded
        expect(subscription_removal.reload).not_to be_discarded
        expect(Entitlement::Entitlement.where(contract:)).to be_empty
        expect_updated_events(before_render, after_render)
      end
    end

    context "with a value and a removal for the same privilege" do
      let(:contract_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "5") }
      let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_max) }

      before do
        contract_value
        removal
      end

      it "discards both, returns the plan value and sends one updated event" do
        before_render = contract_entitlement_render

        expect(result).to be_success
        expect(render(result.entitlement)).to eq(plan_render)
        expect(contract_value.reload).to be_discarded
        expect(removal.reload).to be_discarded
        expect(contract_entitlement.reload).to be_discarded
        expect_updated_events(before_render, plan_render)
      end
    end

    context "when only the contract grants the feature" do
      let(:feature_code) { "storage" }
      let(:privilege_code) { "limit" }
      let(:storage_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: storage) }
      let(:contract_value) { create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: storage_limit, value: "20") }

      before { contract_value }

      it "discards the value, keeps the row and returns the feature without the privilege" do
        after_render = {lago_contract_id: contract.id, feature_code: "storage", source: "contract", values: []}
        before_render = after_render.merge(values: [{privilege_code: "limit", value: 20, plan_value: nil, source: "contract"}])

        expect(result).to be_success
        expect(render(result.entitlement)).to eq(after_render)
        expect(contract_value.reload).to be_discarded
        expect(storage_entitlement.reload).not_to be_discarded
        expect_updated_events(before_render, after_render)
      end
    end

    context "when the contract has no value of its own for the privilege" do
      it_behaves_like "a not found", "entitlement_value"
    end

    context "when the contract has a row for the feature without a value for the privilege" do
      before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_sso, value: "false") }

      it_behaves_like "a not found", "entitlement_value"

      it "keeps the row and its value" do
        result
        expect(contract_entitlement.reload).not_to be_discarded
        expect(kept_contract_values).to eq([["sso", "false"]])
      end
    end

    context "with draft and pending contracts" do
      %i[draft pending].each do |status|
        context "with a #{status} contract" do
          let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }

          before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "5") }

          it "resets the value" do
            expect(result).to be_success
            expect(render(result.entitlement)).to eq(plan_render)
            expect(kept_contract_values).to be_empty
          end
        end
      end
    end

    %i[terminated canceled].each do |status|
      context "with a #{status} contract" do
        let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }
        let(:contract_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "5") }

        before { contract_value }

        it "refuses the write with contract_not_editable and sends nothing" do
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(base: ["contract_not_editable"])
          expect(contract_value.reload).not_to be_discarded
          expect_no_event
        end

        context "with an unknown feature and privilege" do
          let(:feature_code) { "unknown" }
          let(:privilege_code) { "unknown" }

          it "refuses the write as for a known feature" do
            expect(result).not_to be_success
            expect(result.error.messages).to eq(base: ["contract_not_editable"])
          end
        end
      end
    end

    context "without a contract" do
      let(:contract) { nil }

      it "fails with a contract not found" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("contract")
      end
    end

    context "with an unknown feature" do
      let(:feature_code) { "unknown" }

      it_behaves_like "a not found", "feature"
    end

    context "with a feature of another organization" do
      let(:feature_code) { "other_seats" }

      before do
        other_feature = create(:feature, organization: create(:organization), code: "other_seats")
        create(:privilege, organization: other_feature.organization, feature: other_feature, code: "max_admins", value_type: "integer")
      end

      it_behaves_like "a not found", "feature"
    end

    context "with a feature never granted to the contract" do
      let(:feature_code) { "storage" }
      let(:privilege_code) { "limit" }

      it_behaves_like "a not found", "feature"
    end

    context "with a feature removed for the contract" do
      before do
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "5")
        create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats)
      end

      it_behaves_like "a not found", "feature"

      it "keeps the contract value" do
        result
        expect(kept_contract_values).to eq([["max_admins", "5"]])
      end
    end

    context "with an unknown privilege" do
      let(:privilege_code) { "unknown" }

      it_behaves_like "a not found", "privilege"
    end

    context "with a privilege of another feature" do
      let(:privilege_code) { "limit" }

      it_behaves_like "a not found", "privilege"
    end

    context "with a privilege discarded after it was read" do
      let(:privilege_code) { "sso" }

      before do
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_sso, value: "false")
        # A privilege delete holds the feature lock, so the privilege read before it may be discarded since.
        allow_any_instance_of(described_class).to receive(:privilege).and_wrap_original do |original| # rubocop:disable RSpec/AnyInstance
          original.call.tap { Entitlement::Privilege.where(id: it.id).update_all(deleted_at: Time.current) } # rubocop:disable Rails/SkipsModelValidations
        end
      end

      it_behaves_like "a not found", "privilege"
    end

    context "when the feature stops applying to the contract during the reset" do
      before do
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: seats_max, value: "5")
        before_read = Entitlement::SubscriptionEntitlement.for_contract_feature(contract, seats)
        # A plan entitlement or feature delete does not lock the contract, so it can commit between the two reads.
        allow(Entitlement::SubscriptionEntitlement).to receive(:for_contract_feature).and_return(before_read, nil)
      end

      it_behaves_like "a not found", "feature"

      it "rolls the reset back" do
        result
        expect(kept_contract_values).to eq([["max_admins", "5"]])
      end
    end
  end
end
