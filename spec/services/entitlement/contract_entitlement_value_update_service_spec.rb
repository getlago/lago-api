# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementValueUpdateService do
  subject(:result) { described_class.call(contract:, feature_code:, privilege_code:, value:) }

  # The organization factory also creates a webhook endpoint.
  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[entitlement_events]) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:seats) { create(:feature, organization:, code: "seats") }
  let_it_be(:seats_max) { create(:privilege, organization:, feature: seats, code: "max_admins", value_type: "integer") }
  let_it_be(:seats_sso) { create(:privilege, organization:, feature: seats, code: "sso", value_type: "boolean") }
  let_it_be(:seats_tier) do
    create(:privilege, organization:, feature: seats, code: "tier", value_type: "select", config: {select_options: %w[gold silver]})
  end
  let_it_be(:storage) { create(:feature, organization:, code: "storage") }
  let_it_be(:storage_limit) { create(:privilege, organization:, feature: storage, code: "limit", value_type: "integer") }
  let_it_be(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }
  let_it_be(:plan_value, refind: true) { create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: seats_max, value: "3") }

  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature_code) { "seats" }
  let(:privilege_code) { "max_admins" }
  let(:value) { 3 }

  def render(entitlement)
    V2::ContractEntitlementSerializer.new(entitlement).serialize
  end

  def contract_render(values)
    {lago_contract_id: contract.id, feature_code: "seats", source: "plan", values:}
  end

  def contract_entitlement_render
    render(Entitlement::SubscriptionEntitlement.for_contract_feature(contract, seats))
  end

  def contract_rows
    Entitlement::EntitlementValue.joins(:entitlement).where(entitlement: {contract_id: contract.id})
  end

  def removal_rows
    contract.entitlement_removals.reload.map { [it.entitlement_feature_id, it.entitlement_privilege_id] }
  end

  shared_examples "a refused write" do
    it "writes nothing and sends no event" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)

      expect(result).not_to be_success
      expect(contract_rows).to be_empty
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
    end
  end

  shared_examples "a not found" do |resource|
    it_behaves_like "a refused write"

    it "fails with a #{resource} not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq(resource)
    end
  end

  describe "#call" do
    context "with a value equal to the plan value" do
      it "pins it as a contract value that survives a plan value change" do
        expect(result).to be_success
        expect(render(result.entitlement)).to eq(contract_render([{privilege_code: "max_admins", value: 3, plan_value: 3, source: "contract"}]))
        expect(contract_rows.map { [it.privilege, it.value] }).to eq([[seats_max, "3"]])

        plan_value.update!(value: "5")
        expect(contract_entitlement_render).to eq(contract_render([{privilege_code: "max_admins", value: 3, plan_value: 5, source: "contract"}]))
      end

      it "sends one contract_entitlement.updated webhook" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with(
          "contract_entitlement.updated", contract,
          {contract_entitlement: contract_render([{privilege_code: "max_admins", value: 3, plan_value: 3, source: "contract"}])}
        )
      end

      it "keeps the pinned value when the app saves the feature again with the same value" do
        result

        # What GraphQL updateContractEntitlement sends when an admin saves the feature unchanged.
        Entitlement::ContractEntitlementUpdateService.call!(
          contract:, entitlements_params: {"seats" => {"max_admins" => 3}}, partial: false
        )

        plan_value.update!(value: "5")
        expect(contract_entitlement_render).to eq(contract_render([{privilege_code: "max_admins", value: 3, plan_value: 5, source: "contract"}]))
      end
    end

    context "with a privilege of the feature that the plan does not set" do
      let(:privilege_code) { "sso" }
      let(:value) { true }

      it "adds a contract value" do
        expect(result).to be_success
        expect(render(result.entitlement)).to eq(contract_render([
          {privilege_code: "sso", value: true, plan_value: nil, source: "contract"},
          {privilege_code: "max_admins", value: 3, plan_value: 3, source: "plan"}
        ]))
      end
    end

    context "with a draft contract" do
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:) }

      it "pins the value" do
        expect(result).to be_success
        expect(contract_rows.map { [it.privilege, it.value] }).to eq([[seats_max, "3"]])
      end
    end

    context "with a terminated contract" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }

      it_behaves_like "a refused write"

      it "fails with contract_not_editable on base" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(base: ["contract_not_editable"])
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

      it "does not grant it" do
        result
        expect(Entitlement::SubscriptionEntitlement.for_contract_feature(contract, storage)).to be_nil
      end
    end

    context "with a feature removed for the contract" do
      before { Entitlement::ContractFeatureRemoveService.call!(contract:, feature_code: "seats") }

      it "fails with a feature not found and keeps the removal" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
        expect(removal_rows).to eq([[seats.id, nil]])
        expect(contract_rows).to be_empty
      end
    end

    context "with a privilege that is not on the feature" do
      let(:privilege_code) { "limit" }

      it_behaves_like "a not found", "privilege"
    end

    context "with an unknown privilege" do
      let(:privilege_code) { "unknown" }

      it_behaves_like "a not found", "privilege"
    end

    context "with a value of the wrong type" do
      let(:value) { "many" }

      it_behaves_like "a refused write"

      it "fails with value_is_invalid on value" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(value: ["value_is_invalid"])
        expect(result.error.codes).to eq(value: ["value_is_invalid"])
      end
    end

    context "with an object value" do
      let(:value) { {"admins" => 3} }

      it_behaves_like "a refused write"

      it "fails with value_is_invalid on value" do
        expect(result.error.codes).to eq(value: ["value_is_invalid"])
      end
    end

    context "with a value outside the select options" do
      let(:privilege_code) { "tier" }
      let(:value) { "bronze" }

      it_behaves_like "a refused write"

      it "fails with the allowed values on value" do
        expect(result.error.codes).to eq(value: ["value_not_in_select_options"])
        expect(result.error.meta).to eq(value: {allowed_values: %w[gold silver]})
      end
    end

    context "with more values on the feature than the limit" do
      let(:privilege_code) { "sso" }
      let(:value) { true }

      before { stub_const("Entitlement::Concerns::EntitlementLimitsConcern::MAX_ENTITLEMENT_VALUES", 1) }

      it_behaves_like "a refused write"

      it "fails with too_many_values on value" do
        expect(result.error.messages).to eq(value: ["too_many_values"])
        expect(result.error.codes).to eq(value: ["too_many_values"])
        expect(result.error.meta).to eq(value: {max_items: 1})
      end
    end

    context "with a null value" do
      let(:value) { nil }

      it "removes the plan value for the contract and returns the entitlement after" do
        expect(result).to be_success
        expect(render(result.entitlement)).to eq(contract_render([{privilege_code: "max_admins", value: nil, plan_value: 3, source: "contract"}]))
        expect(removal_rows).to eq([[nil, seats_max.id]])
        expect(plan_value.reload).not_to be_discarded
      end

      context "when the plan sets no value for the privilege" do
        let(:privilege_code) { "sso" }

        it_behaves_like "a refused write"

        it "fails with value_is_mandatory on value" do
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq(value: ["value_is_mandatory"])
          expect(removal_rows).to be_empty
        end
      end

      context "when the feature is unknown" do
        let(:feature_code) { "unknown" }

        it_behaves_like "a not found", "feature"
      end
    end
  end
end
