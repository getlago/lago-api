# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementCoreUpdateService do
  before_all do
    create_default(:customer)
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:plan) { create(:plan, organization:) }
  let_it_be(:subscription) { create(:subscription, organization:, plan:) }

  let(:seats) { create(:feature, organization:, code: "seats", name: "Nb users") }
  let(:seats_max) { create(:privilege, feature: seats, code: "max", name: "Max", value_type: "integer") }
  let(:seats_reset) { create(:privilege, feature: seats, code: "reset", name: "Password Reset", value_type: "boolean") }

  let_it_be(:same_code_feature) { create(:feature, organization: create(:organization), code: "seats", name: "Nb users") }

  before do
    seats_reset
    seats_max
    same_code_feature
  end

  # The core service takes no lock: it relies on the contract lock that ContractEntitlementUpdateService takes
  # before it reads plan_entitlement and sub_entitlement. Its specs cover the concurrent writes.
  describe "#call" do
    subject(:result) do
      described_class.call(
        contract:,
        feature: seats,
        plan_entitlement: contract_plan_entitlement,
        sub_entitlement: contract_entitlement,
        privilege_params:,
        path:,
        partial:,
        pinned:
      )
    end

    let(:path) { nil }
    let(:partial) { true }
    let(:pinned) { false }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, catalog_plan:) }
    let(:catalog_plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }
    let(:contract_plan_entitlement) { catalog_plan.entitlements.includes(values: :privilege).find_by(feature: seats) }
    let(:contract_entitlement) { contract.entitlements.includes(values: :privilege).find_by(feature: seats) }

    def contract_values
      Entitlement::SubscriptionEntitlement.for_contract(contract).find { it.code == "seats" }
        &.privileges&.to_h { [it.code, Utils::Entitlement.cast_value(it.value, it.value_type)] }
    end

    context "when the catalog plan grants the feature" do
      before { create(:entitlement_value, entitlement: catalog_plan_entitlement, privilege: seats_max, value: 10) }

      context "with another value" do
        let(:privilege_params) { {seats_max.code => 60} }

        it "stores an override on the contract" do
          expect(result).to be_success
          expect(contract_values).to eq("max" => 60)
          expect(contract.entitlements.sole.values.sole.value).to eq("60")
          expect(subscription.entitlements).to be_empty
        end
      end

      context "with the value of the catalog plan" do
        let(:privilege_params) { {seats_max.code => 10} }

        let(:override) { create(:entitlement, :contract, organization:, contract:, feature: seats, created_at: 1.day.ago, updated_at: 1.day.ago) }
        let(:override_value) { create(:entitlement_value, entitlement: override, privilege: seats_max, value: 60, updated_at: 1.day.ago) }
        let(:removal) do
          create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_reset, updated_at: 1.day.ago)
        end

        before do
          override_value
          override.update_column(:updated_at, 1.day.ago) # rubocop:disable Rails/SkipsModelValidations
          removal
        end

        it "drops the override and the removals of the contract" do
          expect(result).to be_success
          expect(contract.entitlements.reload).to be_empty
          expect(contract.entitlement_removals.reload).to be_empty
          expect(contract_values).to eq("max" => 10)
        end

        it "sets updated_at on the rows it discards" do
          freeze_time do
            result

            expect(Entitlement::EntitlementValue.with_discarded.find(override_value.id).updated_at).to eq(Time.current)
            expect(Entitlement::SubscriptionFeatureRemoval.with_discarded.find(removal.id).updated_at).to eq(Time.current)
          end
        end

        context "with pinned: true" do
          let(:pinned) { true }

          it "keeps the override with the plan value and drops the removal of the privilege sent only" do
            expect(result).to be_success
            expect(contract.entitlements.reload).to eq([override])
            expect(override.values.reload.map { [it.id, it.value] }).to eq([[override_value.id, "10"]])
            expect(contract.entitlement_removals.reload).to eq([removal])
            expect(contract_values).to eq("max" => 10)
          end
        end
      end

      context "with the value of the catalog plan and no override on the contract" do
        let(:privilege_params) { {seats_max.code => 10} }

        before { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_reset) }

        it "drops the removals of the feature's privileges without writing an override" do
          expect(result).to be_success
          expect(Entitlement::Entitlement.with_discarded.where(contract:)).to be_empty
          expect(contract.entitlement_removals.reload).to be_empty
          expect(contract_values).to eq("max" => 10)
        end

        context "with pinned: true" do
          let(:pinned) { true }

          before { create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats) }

          it "writes a contract row with the plan value, which a later plan change does not move" do
            expect(result).to be_success

            contract_entitlement = contract.entitlements.reload.sole
            expect(contract_entitlement.values.map { [it.privilege.code, it.value] }).to eq([["max", "10"]])
            expect(contract.entitlement_removals.reload.map(&:entitlement_privilege_id)).to eq([seats_reset.id])

            catalog_plan_entitlement.values.sole.update!(value: 20)
            max = Entitlement::SubscriptionEntitlement.for_contract(contract).sole.privileges.sole
            expect([max.subscription_value, max.plan_value]).to eq(%w[10 20])
            expect(contract_values).to eq("max" => 10)
          end
        end
      end

      context "with the value of the catalog plan already pinned on the contract" do
        let(:privilege_params) { {seats_max.code => 10} }
        let(:pinned) { true }
        let(:pin) { create(:entitlement, :contract, organization:, contract:, feature: seats) }
        let(:pin_value) { create(:entitlement_value, entitlement: pin, privilege: seats_max, value: 10, updated_at: 1.day.ago) }

        before { pin_value }

        it "writes nothing" do
          expect(result).to be_success
          expect(Entitlement::EntitlementValue.with_discarded.where(entitlement: pin).map { [it.id, it.updated_at] })
            .to eq([[pin_value.id, pin_value.updated_at]])
        end
      end
    end

    context "when only the contract grants the feature" do
      let(:privilege_params) { {seats_max.code => 60, seats_reset.code => true} }

      it "adds the feature to the contract" do
        expect(result).to be_success
        expect(contract.entitlements.sole.feature).to eq(seats)
        expect(contract_values).to eq("max" => 60, "reset" => true)
      end
    end

    context "with partial: false" do
      let(:partial) { false }

      def removal_rows(contract = self.contract)
        contract.entitlement_removals.reload.map { [it.organization_id, it.entitlement_feature_id, it.entitlement_privilege_id] }
      end

      def call_again
        described_class.call(
          contract:,
          feature: seats.reload,
          plan_entitlement: catalog_plan.entitlements.includes(values: :privilege).find_by(feature: seats),
          sub_entitlement: contract.entitlements.includes(values: :privilege).find_by(feature: seats),
          privilege_params:,
          partial: false
        )
      end

      context "when the catalog plan grants the feature" do
        before do
          create(:entitlement_value, entitlement: catalog_plan_entitlement, privilege: seats_max, value: 10)
          create(:entitlement_value, entitlement: catalog_plan_entitlement, privilege: seats_reset, value: true)
        end

        context "with a plan privilege left out" do
          let(:privilege_params) { {seats_max.code => 60} }

          it "writes one removal for it, even when called again" do
            expect(result).to be_success
            expect(contract_values).to eq("max" => 60)
            expect(removal_rows).to eq([[organization.id, nil, seats_reset.id]])
            expect(contract.entitlement_removals.sole.contract_id).to eq(contract.id)

            expect(call_again).to be_success
            expect(Entitlement::SubscriptionFeatureRemoval.with_discarded.where(contract:).count).to eq(1)
            expect(contract_values).to eq("max" => 60)
          end
        end

        context "when a privilege sent was removed on the contract" do
          let(:privilege_params) { {seats_max.code => 60} }
          let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_max) }

          before { removal }

          it "discards its removal and writes one for the privilege left out" do
            expect(result).to be_success
            expect(contract_values).to eq("max" => 60)
            expect(contract.entitlements.sole.values.sole.value).to eq("60")
            expect(removal.reload).to be_discarded
            expect(removal_rows).to eq([[organization.id, nil, seats_reset.id]])
          end
        end

        context "with a plan privilege overridden by the contract left out" do
          let(:privilege_params) { {seats_reset.code => false} }
          let(:override) { create(:entitlement, :contract, organization:, contract:, feature: seats) }
          let(:override_value) { create(:entitlement_value, entitlement: override, privilege: seats_max, value: 60) }

          before { override_value }

          it "discards the override and writes one removal" do
            expect(result).to be_success
            expect(override_value.reload).to be_discarded
            expect(removal_rows).to eq([[organization.id, nil, seats_max.id]])
            expect(contract_values).to eq("reset" => false)
          end
        end

        context "with the sent privileges overridden or not" do
          let(:privilege_params) { {seats_max.code => 60, seats_reset.code => false} }
          let(:override) { create(:entitlement, :contract, organization:, contract:, feature: seats) }

          before { create(:entitlement_value, entitlement: override, privilege: seats_max, value: 60) }

          it "keeps or sets their values without removal" do
            expect(result).to be_success
            expect(contract_values).to eq("max" => 60, "reset" => false)
            expect(removal_rows).to be_empty
          end
        end

        context "when the last override of the contract row is left out" do
          let(:privilege_params) { {seats_reset.code => true} }
          let(:override) { create(:entitlement, :contract, organization:, contract:, feature: seats) }

          before { create(:entitlement_value, entitlement: override, privilege: seats_max, value: 60) }

          it "discards the empty contract row" do
            expect(result).to be_success
            expect(override.reload).to be_discarded
            expect(removal_rows).to eq([[organization.id, nil, seats_max.id]])
            expect(contract_values).to eq("reset" => true)
          end
        end

        context "with a privilege discarded before the call" do
          let(:privilege_params) { {seats_max.code => 60} }

          before do
            Entitlement::EntitlementValue.where(privilege: seats_reset).find_each(&:discard!)
            seats_reset.discard!
          end

          it "writes no removal for it" do
            expect(result).to be_success
            expect(Entitlement::SubscriptionFeatureRemoval.with_discarded.where(contract:)).to be_empty
            expect(contract_values).to eq("max" => 60)
          end
        end

        context "when ContractFeaturePrivilegeRemoveService removes the same privilege on another contract" do
          let(:privilege_params) { {seats_reset.code => true} }
          let(:other_contract) { create(:contract, organization:, catalog_plan:) }

          before do
            [contract, other_contract].each do |owner|
              entitlement = create(:entitlement, :contract, organization:, contract: owner, feature: seats)
              create(:entitlement_value, entitlement:, privilege: seats_max, value: 60)
            end
          end

          it "writes the same rows" do
            expect(result).to be_success
            expect(
              Entitlement::ContractFeaturePrivilegeRemoveService.call(contract: other_contract, feature_code: "seats", privilege_code: "max")
            ).to be_success

            expect(removal_rows).to eq([[organization.id, nil, seats_max.id]])
            expect(removal_rows(other_contract)).to eq(removal_rows)
            [contract, other_contract].each do |owner|
              expect(Entitlement::Entitlement.where(contract: owner)).to be_empty
              owner_values = Entitlement::EntitlementValue.with_discarded
                .where(entitlement: Entitlement::Entitlement.with_discarded.where(contract: owner))
              expect(owner_values.map { [it.entitlement_privilege_id, it.discarded?] }).to eq([[seats_max.id, true]])
            end
          end
        end
      end

      context "when the input equals the plan values and the contract overrides another privilege" do
        let(:privilege_params) { {seats_max.code => 10} }
        let(:override) { create(:entitlement, :contract, organization:, contract:, feature: seats) }

        before do
          create(:entitlement_value, entitlement: catalog_plan_entitlement, privilege: seats_max, value: 10)
          create(:entitlement_value, entitlement: override, privilege: seats_reset, value: true)
        end

        it "restores the plan default" do
          expect(result).to be_success
          expect(Entitlement::Entitlement.where(contract:)).to be_empty
          expect(Entitlement::EntitlementValue.where(entitlement: override)).to be_empty
          expect(removal_rows).to be_empty
          expect(contract_values).to eq("max" => 10)
        end

        context "with a removal of the other privilege" do
          before { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: seats_reset) }

          it "discards the removal with the overrides" do
            expect(result).to be_success
            expect(Entitlement::Entitlement.where(contract:)).to be_empty
            expect(removal_rows).to be_empty
          end
        end

        context "when merging" do
          let(:partial) { true }

          it "keeps the other override" do
            expect(result).to be_success
            expect(contract_values).to eq("max" => 10, "reset" => true)
          end
        end

        context "with pinned: true" do
          let(:pinned) { true }

          before { create(:subscription_feature_removal, :contract, organization:, contract:, feature: seats) }

          it "replaces the overrides with the plan value pinned instead of restoring the plan default" do
            expect(result).to be_success
            expect(contract.entitlements.reload).to eq([override])
            expect(override.values.reload.map { [it.privilege.code, it.value] }).to eq([["max", "10"]])
            expect(removal_rows).to be_empty
            expect(contract_values).to eq("max" => 10)
          end
        end
      end

      context "when only the contract grants the feature" do
        let(:override) { create(:entitlement, :contract, organization:, contract:, feature: seats) }
        let(:override_value) { create(:entitlement_value, entitlement: override, privilege: seats_reset, value: true) }

        before { override_value }

        context "with a contract-only value left out" do
          let(:privilege_params) { {seats_max.code => 60} }

          it "discards the value without removal" do
            expect(result).to be_success
            expect(override_value.reload.deleted_at).to be_present
            expect(Entitlement::SubscriptionFeatureRemoval.with_discarded.where(contract:)).to be_empty
            expect(contract_values).to eq("max" => 60)
          end
        end

        context "with no privilege" do
          let(:privilege_params) { {} }

          it "keeps the contract row without values" do
            expect(result).to be_success
            expect(contract.entitlements.reload.sole).to eq(override)
            expect(Entitlement::EntitlementValue.where(entitlement: override)).to be_empty
            expect(removal_rows).to be_empty
          end
        end
      end
    end

    context "when merging with a plan privilege left out" do
      let(:privilege_params) { {seats_max.code => 60} }

      before do
        create(:entitlement_value, entitlement: catalog_plan_entitlement, privilege: seats_max, value: 10)
        create(:entitlement_value, entitlement: catalog_plan_entitlement, privilege: seats_reset, value: true)
      end

      it "keeps its value without removal" do
        expect(result).to be_success
        expect(contract_values).to eq("max" => 60, "reset" => true)
        expect(contract.entitlement_removals.reload).to be_empty
      end
    end

    context "with the path of the entry" do
      let(:path) { :"entitlements.seats" }

      before { create(:entitlement_value, entitlement: catalog_plan_entitlement, privilege: seats_max, value: 10) }

      context "with an unknown privilege" do
        let(:privilege_params) { {seats_max.code => 60, "unknown" => 1} }

        it "fails on the path of the privilege before any write" do
          expect { result }.to raise_error(BaseService::NotFoundFailure) do |error|
            expect(error.error_code).to eq("privilege_not_found")
            expect(error.result.failed_field).to eq(:"entitlements.seats.unknown")
          end
          expect(contract.entitlements.reload).to be_empty
        end
      end

      context "with a value of the wrong type equal to the catalog plan value once cast" do
        let(:privilege_params) { {seats_max.code => "10.0"} }

        it "fails on the path of the privilege" do
          expect { result }.to raise_error(BaseService::ValidationFailure) do |error|
            expect(error.messages).to eq(max_privilege_value: ["value_is_invalid"])
            expect(error.codes).to eq("entitlements.seats.max": ["value_is_invalid"])
          end
        end
      end

      context "with a value that the entitlement value refuses" do
        let(:privilege_params) { {seats_max.code => nil} }

        it "fails on the path of the privilege with the key of the privilege value" do
          expect { result }.to raise_error(BaseService::ValidationFailure) do |error|
            expect(error.messages).to eq(max_privilege_value: ["value_is_mandatory"])
            expect(error.codes).to eq("entitlements.seats.max": ["value_is_mandatory"])
          end
          expect(contract.entitlements.reload).to be_empty
        end
      end
    end
  end
end
