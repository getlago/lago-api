# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementGrantService do
  subject(:result) { described_class.call(contract:, feature_code:, values:) }

  # The organization factory also creates a webhook endpoint.
  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[entitlement_events]) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:seats) { create(:feature, organization:, code: "seats") }
  let_it_be(:seats_max) { create(:privilege, organization:, feature: seats, code: "max", value_type: "integer") }
  let_it_be(:beta_reports) { create(:feature, organization:, code: "beta_reports") }
  let_it_be(:beta_limit) { create(:privilege, organization:, feature: beta_reports, code: "limit", value_type: "integer") }
  let_it_be(:beta_tier) do
    create(:privilege, organization:, feature: beta_reports, code: "tier", value_type: "select", config: {select_options: %w[gold silver]})
  end
  let_it_be(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }
  let_it_be(:plan_value) { create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: seats_max, value: "50") }

  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature_code) { "beta_reports" }
  let(:values) { [{"privilege_code" => "limit", "value" => 10}] }

  before { allow(Utils::ActivityLog).to receive(:produce).and_call_original }

  def render(entitlement)
    V2::ContractEntitlementSerializer.new(entitlement).serialize
  end

  def contract_entitlement(feature)
    Entitlement::SubscriptionEntitlement.for_contract_feature(contract, feature)
  end

  def contract_entitlement_rows
    Entitlement::Entitlement.where(contract_id: contract.id)
  end

  def contract_value_rows
    Entitlement::EntitlementValue.joins(:entitlement).where(entitlement: {contract_id: contract.id})
  end

  def removal_rows
    contract.entitlement_removals.reload.map { [it.entitlement_feature_id, it.entitlement_privilege_id] }
  end

  shared_examples "a refused write" do
    it "writes nothing and sends no event" do
      contract
      expect { result }
        .to not_have_enqueued_job(SendWebhookJob)
        .and not_change(Entitlement::Entitlement, :count)
        .and not_change(Entitlement::EntitlementValue, :count)
        .and not_change(Entitlement::SubscriptionFeatureRemoval, :count)

      expect(result).not_to be_success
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

  shared_examples "a request error" do |codes|
    it_behaves_like "a refused write"

    it "fails with #{codes}" do
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.codes).to eq(codes)
    end
  end

  describe "#call" do
    context "with a feature the plan lacks" do
      it "grants it with its values pinned as contract values" do
        expect(result).to be_success
        expect(render(result.entitlement)).to eq(
          lago_contract_id: contract.id,
          feature_code: "beta_reports",
          source: "contract",
          values: [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
        )
        expect(contract_value_rows.map { [it.entitlement.entitlement_feature_id, it.privilege, it.value] })
          .to eq([[beta_reports.id, beta_limit, "10"]])
        expect(render(contract_entitlement(beta_reports))).to eq(render(result.entitlement))
      end

      it "sends one contract_entitlement.created webhook" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(:once).with(
          "contract_entitlement.created", contract,
          {
            contract_entitlement: {
              lago_contract_id: contract.id,
              feature_code: "beta_reports",
              source: "contract",
              values: [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
            }
          }
        )
      end

      context "with symbol keys" do
        let(:values) { [{privilege_code: "limit", value: 10}] }

        it "grants it with its values" do
          expect(result).to be_success
          expect(contract_value_rows.map { [it.privilege, it.value] }).to eq([[beta_limit, "10"]])
        end
      end

      context "with a boolean privilege granted with false" do
        let(:values) { [{"privilege_code" => "enabled", "value" => false}] }

        before { create(:privilege, organization:, feature: beta_reports, code: "enabled", value_type: "boolean") }

        it "grants it with the false value" do
          expect(result).to be_success
          expect(render(result.entitlement)[:values])
            .to eq([{privilege_code: "enabled", value: false, plan_value: nil, source: "contract"}])
        end
      end

      context "with nil values" do
        let(:values) { nil }

        it "grants it with no values" do
          expect(result).to be_success
          expect(render(result.entitlement)).to eq(
            lago_contract_id: contract.id, feature_code: "beta_reports", source: "contract", values: []
          )
          expect(contract_entitlement_rows.pluck(:entitlement_feature_id)).to eq([beta_reports.id])
          expect(contract_value_rows).to be_empty
        end
      end

      context "with empty values" do
        let(:values) { [] }

        it "grants it with no values" do
          expect(result).to be_success
          expect(contract_entitlement_rows.pluck(:entitlement_feature_id)).to eq([beta_reports.id])
        end
      end

      context "with numeric codes" do
        let(:feature_code) { 123 }
        let(:values) { [{"privilege_code" => 5, "value" => 7}] }

        before do
          numbered = create(:feature, organization:, code: "123")
          create(:privilege, organization:, feature: numbered, code: "5", value_type: "integer")
        end

        it "grants the feature of the same string code" do
          expect(result).to be_success
          expect(result.entitlement.code).to eq("123")
          expect(contract_value_rows.map { [it.privilege.code, it.value] }).to eq([["5", "7"]])
        end
      end

      context "with a pending contract" do
        let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }

        it "grants it" do
          expect(result).to be_success
          expect(contract_value_rows.map { [it.privilege, it.value] }).to eq([[beta_limit, "10"]])
        end
      end

      context "with a draft contract" do
        let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:) }

        it "grants it" do
          expect(result).to be_success
          expect(contract_value_rows.map { [it.privilege, it.value] }).to eq([[beta_limit, "10"]])
        end
      end
    end

    context "with a plan feature removed for the contract" do
      let(:feature_code) { "seats" }
      let(:values) { nil }

      before do
        Entitlement::ContractEntitlementValueUpdateService.call!(contract:, feature_code: "seats", privilege_code: "max", value: 60)
        Entitlement::ContractFeatureRemoveService.call!(contract:, feature_code: "seats")
        clear_enqueued_jobs
      end

      it "drops the removal and gives the plan values back" do
        expect(removal_rows).to eq([[seats.id, nil]])

        expect(result).to be_success
        expect(render(result.entitlement)).to eq(
          lago_contract_id: contract.id,
          feature_code: "seats",
          source: "plan",
          values: [{privilege_code: "max", value: 50, plan_value: 50, source: "plan"}]
        )
        expect(removal_rows).to be_empty
        expect(contract_value_rows).to be_empty
      end

      # The after-commit blocks of the setup run again in the next test transaction, so the matcher of the grant
      # example above, which fails on any job enqueued before the commit, does not apply here.
      it "sends one contract_entitlement.created webhook" do
        expect { result }.to have_enqueued_job(SendWebhookJob).exactly(:once).with(
          "contract_entitlement.created", contract,
          {
            contract_entitlement: {
              lago_contract_id: contract.id,
              feature_code: "seats",
              source: "plan",
              values: [{privilege_code: "max", value: 50, plan_value: 50, source: "plan"}]
            }
          }
        )
      end

      context "with a value" do
        let(:values) { [{"privilege_code" => "max", "value" => 70}] }

        it "pins it as a contract value" do
          expect(result).to be_success
          expect(render(result.entitlement)).to eq(
            lago_contract_id: contract.id,
            feature_code: "seats",
            source: "plan",
            values: [{privilege_code: "max", value: 70, plan_value: 50, source: "contract"}]
          )
          expect(removal_rows).to be_empty
        end
      end

      context "with a value equal to the plan value" do
        let(:values) { [{"privilege_code" => "max", "value" => 50}] }

        it "keeps it as a contract value" do
          expect(result).to be_success
          expect(render(result.entitlement)[:values]).to eq([{privilege_code: "max", value: 50, plan_value: 50, source: "contract"}])
          expect(contract_value_rows.map { [it.privilege, it.value] }).to eq([[seats_max, "50"]])
        end
      end
    end

    context "with a plan feature that applies to the contract" do
      let(:feature_code) { "seats" }
      let(:values) { [{"privilege_code" => "max", "value" => 70}] }

      it_behaves_like "a request error", {feature_code: ["value_already_exist"]}

      it "keeps the plan value" do
        result
        expect(render(contract_entitlement(seats))[:values]).to eq([{privilege_code: "max", value: 50, plan_value: 50, source: "plan"}])
      end
    end

    context "with a feature already granted to the contract" do
      let(:values) { [{"privilege_code" => "limit", "value" => 20}] }

      before do
        granted = create(:entitlement, :contract, organization:, contract:, feature: beta_reports)
        create(:entitlement_value, organization:, entitlement: granted, privilege: beta_limit, value: "10")
      end

      it_behaves_like "a request error", {feature_code: ["value_already_exist"]}

      it "keeps the granted value" do
        result
        expect(contract_value_rows.map { [it.privilege, it.value] }).to eq([[beta_limit, "10"]])
      end
    end

    context "when the insert hits the contract entitlement unique index" do
      before do
        # A concurrent grant inserts the same entitlement after this one read the contract entitlements.
        allow(Entitlement::Entitlement).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs)
          original.call(*args, **kwargs)
        end
      end

      it_behaves_like "a request error", {feature_code: ["value_already_exist"]}
    end

    context "with a blank feature_code" do
      let(:feature_code) { "" }

      it_behaves_like "a request error", {feature_code: ["value_is_mandatory"]}
    end

    context "with a nil feature_code and an invalid item" do
      let(:feature_code) { nil }
      let(:values) { [{"value" => 10}] }

      it_behaves_like "a request error", {feature_code: ["value_is_mandatory"]}
    end

    context "with an item without privilege_code" do
      let(:values) { [{"privilege_code" => "limit", "value" => 10}, {"value" => "gold"}] }

      it_behaves_like "a request error", {"values[1].privilege_code": ["value_is_mandatory"]}
    end

    context "with an item with a blank privilege_code" do
      let(:values) { [{"privilege_code" => " ", "value" => 10}] }

      it_behaves_like "a request error", {"values[0].privilege_code": ["value_is_mandatory"]}
    end

    context "with an item without value" do
      let(:values) { [{"privilege_code" => "limit"}] }

      it_behaves_like "a request error", {"values[0].value": ["value_is_mandatory"]}
    end

    context "with an item with a nil value" do
      let(:values) { [{"privilege_code" => "limit", "value" => 10}, {privilege_code: "tier", value: nil}] }

      it_behaves_like "a request error", {"values[1].value": ["value_is_mandatory"]}
    end

    context "with a repeated privilege_code" do
      let(:values) { [{"privilege_code" => "limit", "value" => 10}, {"privilege_code" => "limit", "value" => 20}] }

      it_behaves_like "a request error", {"values[1].privilege_code": ["value_already_exist"]}
    end

    context "with a repeated privilege_code and a later item without value" do
      let(:values) { [{"privilege_code" => "limit", "value" => 10}, {"privilege_code" => "limit", "value" => 20}, {"privilege_code" => "tier"}] }

      it_behaves_like "a request error", {"values[2].value": ["value_is_mandatory"]}
    end

    context "with an unknown feature" do
      let(:feature_code) { "unknown" }
      let(:values) { [] }

      it_behaves_like "a not found", "feature"
    end

    context "with an unknown privilege" do
      let(:values) { [{"privilege_code" => "unknown", "value" => 10}] }

      it_behaves_like "a not found", "privilege"
    end

    context "with a value of the wrong type" do
      let(:values) { [{"privilege_code" => "tier", "value" => "gold"}, {"privilege_code" => "limit", "value" => "many"}] }

      it_behaves_like "a request error", {"values[1].value": ["value_is_invalid"]}
    end

    context "with a select value outside the options" do
      let(:values) { [{"privilege_code" => "limit", "value" => 10}, {"privilege_code" => "tier", "value" => "bronze"}] }

      it_behaves_like "a request error", {"values[1].value": ["value_not_in_select_options"]}

      it "names the allowed values on its value" do
        expect(result.error.meta).to eq("values[1].value": {allowed_values: %w[gold silver]})
      end
    end

    context "with more values than the limit" do
      let(:feature_code) { "storage" }
      # One value per privilege: 51 privileges, one over MAX_ENTITLEMENT_VALUES (50).
      let(:values) { Array.new(51) { {"privilege_code" => "p_#{it}", "value" => "x"} } }

      before do
        storage = create(:feature, organization:, code: "storage")
        now = Time.current
        rows = Array.new(51) do
          {organization_id: organization.id, entitlement_feature_id: storage.id, code: "p_#{it}", value_type: "string", config: {}, created_at: now, updated_at: now}
        end
        Entitlement::Privilege.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
      end

      it_behaves_like "a request error", {values: ["too_many_values"]}

      it "names the limit on values" do
        expect(result.error.meta).to eq(values: {max_items: 50})
      end
    end

    context "when the contract already has the maximum number of entitlements" do
      let(:values) { [] }

      before do
        # seats and 199 bulk features on the plan: 200 entitlements, the limit; the grant would make 201.
        now = Time.current
        rows = bulk_create_features(organization, 199).values.map do |feature_id|
          {organization_id: organization.id, catalog_plan_id: catalog_plan.id, entitlement_feature_id: feature_id, created_at: now, updated_at: now}
        end
        Entitlement::Entitlement.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
      end

      it_behaves_like "a request error", {base: ["too_many_entitlements"]}

      it "names the limit on base" do
        expect(Entitlement::SubscriptionEntitlement.for_contract(contract).size).to eq(200)
        expect(result.error.meta).to eq(base: {max_items: 200})
      end
    end

    context "with a terminated contract" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }

      it_behaves_like "a request error", {base: ["contract_not_editable"]}
    end

    context "without a contract" do
      let(:contract) { nil }

      it "fails with a contract not found" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("contract")
      end

      context "with an invalid request" do
        let(:feature_code) { "" }

        it "fails with a contract not found first" do
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("contract")
        end
      end
    end

    context "without the entitlement_events flag" do
      before { organization.update!(feature_flags: []) }

      it "grants the feature and sends no event" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect(result).to be_success
        expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
      end
    end
  end
end
