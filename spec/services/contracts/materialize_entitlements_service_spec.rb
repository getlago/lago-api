# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::MaterializeEntitlementsService do
  subject(:result) { described_class.call(contract:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:seats, refind: true) { create(:feature, organization:, code: "seats") }
  let_it_be(:max, refind: true) { create(:privilege, organization:, feature: seats, code: "max", value_type: "integer") }
  let_it_be(:sso) { create(:feature, organization:, code: "sso") }

  let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, sync_from_plan: false) }

  before do
    seats_entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats)
    create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: max, value: "10")
    create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso)
    # Another plan's entitlement, which the contract must not get.
    create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: create(:feature, organization:))
  end

  it "copies the plan's entitlements and their values onto the contract" do
    expect(result).to be_success

    copies = contract.entitlements.includes(:values).index_by(&:entitlement_feature_id)
    expect(copies.keys).to match_array([seats.id, sso.id])
    expect(copies[seats.id]).to have_attributes(organization_id: organization.id, catalog_plan_id: nil)
    expect(copies[seats.id].values.sole).to have_attributes(organization_id: organization.id, privilege: max, value: "10")
    expect(copies[sso.id].values).to be_empty
  end

  it "sends no entitlement event, as the contract is created with them" do
    expect { result }.not_to have_enqueued_job(SendWebhookJob)
  end

  context "when a feature of the plan is being deleted" do
    before do
      # The deletion commits between the read of the features and the copy.
      allow(organization).to receive(:features).and_wrap_original do |original|
        Entitlement::FeatureDestroyService.call!(feature: Entitlement::Feature.find(seats.id))
        original.call
      end
      allow(contract).to receive(:organization).and_return(organization)
    end

    it "leaves it out" do
      expect(result).to be_success
      expect(contract.entitlements.map(&:feature)).to eq([sso])
    end
  end

  context "when a privilege is deleted" do
    before { Entitlement::PrivilegeDestroyService.call!(privilege: max) }

    it "copies the feature without its value" do
      expect(result).to be_success
      expect(contract.entitlements.find_by(feature: seats).values).to be_empty
    end
  end

  context "when the contract already has entitlements" do
    let(:entitlement) { create(:entitlement, :contract, organization:, contract:, feature: seats) }
    let(:value) { create(:entitlement_value, organization:, entitlement:, privilege: max, value: "3") }
    let(:other_contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, sync_from_plan: false) }
    let(:other_entitlement) { create(:entitlement, :contract, organization:, contract: other_contract, feature: seats) }

    before { [value, other_entitlement] }

    it "replaces them with the plan's, and leaves the other contracts" do
      expect(result).to be_success
      expect(contract.entitlements.map(&:feature)).to match_array([seats, sso])
      expect(contract.entitlements.find_by(feature: seats).values.sole.value).to eq("10")
      expect(entitlement.reload).to be_discarded
      expect(Entitlement::EntitlementValue.with_discarded.find(value.id)).to be_discarded
      expect(other_contract.entitlements).to eq([other_entitlement])
    end

    context "when the contract has no plan" do
      let(:contract) { create(:contract, :draft, organization:, customer:) }

      it "leaves it none" do
        expect(result).to be_success
        expect(contract.entitlements).to be_empty
        expect(Entitlement::EntitlementValue.with_discarded.find(value.id)).to be_discarded
      end
    end

    context "when the contract follows its plan" do
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:) }

      it "leaves it none, as it reads them through its plan" do
        expect(result).to be_success
        expect(contract.entitlements).to be_empty
        expect(entitlement.reload).to be_discarded
      end
    end
  end

  context "when the contract removed a feature of its plan" do
    let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, entitlement_feature_id: sso.id) }

    before { removal }

    it "copies the feature, and discards the removal" do
      expect(result).to be_success
      expect(contract.entitlements.map(&:feature)).to match_array([seats, sso])
      expect(removal.reload).to be_discarded
    end
  end

  context "with keep_current" do
    subject(:result) { described_class.call(contract:, keep_current: true) }

    let(:min) { create(:privilege, organization:, feature: seats, code: "min", value_type: "integer") }

    before do
      plan_entitlement = catalog_plan.entitlements.find_by(feature: seats)
      create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: min, value: "1")
    end

    def values(feature)
      contract.entitlements.find_by(feature:).values.to_h { [it.privilege.code, it.value] }
    end

    it "copies all the plan grants to a contract without entitlements" do
      expect(result).to be_success
      expect(contract.entitlements.map(&:feature)).to match_array([seats, sso])
      expect(values(seats)).to eq("max" => "10", "min" => "1")
    end

    context "when the contract overrides a value" do
      let(:own_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: seats) }

      before { create(:entitlement_value, organization:, entitlement: own_entitlement, privilege: max, value: "50") }

      it "keeps it, and adds the plan's other values to the same entitlement" do
        expect(result).to be_success
        expect(contract.entitlements.find_by(feature: seats)).to eq(own_entitlement)
        expect(values(seats)).to eq("max" => "50", "min" => "1")
        expect(contract.entitlements.map(&:feature)).to match_array([seats, sso])
      end
    end

    context "when the contract removed a feature and a privilege" do
      let(:removals) do
        [
          create(:subscription_feature_removal, :contract, organization:, contract:, entitlement_feature_id: sso.id),
          create(:subscription_feature_removal, :contract, organization:, contract:, entitlement_privilege_id: max.id)
        ]
      end

      before { removals }

      it "leaves them out, and discards the removals" do
        expect(result).to be_success
        expect(contract.entitlements.sole.feature).to eq(seats)
        expect(values(seats)).to eq("min" => "1")
        expect(removals.map(&:reload)).to all(be_discarded)
      end

      # The contract got its own value while its plan didn't grant the feature.
      context "when the contract has its own value for the removed privilege" do
        before do
          own_entitlement = create(:entitlement, :contract, organization:, contract:, feature: seats)
          create(:entitlement_value, organization:, entitlement: own_entitlement, privilege: max, value: "50")
        end

        it "leaves it out, as the removal hid it" do
          expect(result).to be_success
          expect(values(seats)).to eq("min" => "1")
        end

        context "when the plan no longer sets the privilege" do
          before { Entitlement::EntitlementValue.where(entitlement: catalog_plan.entitlements, privilege: max).discard_all! }

          it "keeps it, as the removal hid nothing" do
            expect(result).to be_success
            expect(values(seats)).to eq("max" => "50", "min" => "1")
          end
        end
      end
    end

    context "when the contract removed a privilege of a feature that its plan no longer has" do
      before { create(:subscription_feature_removal, :contract, organization:, contract:, entitlement_privilege_id: other_privilege.id) }

      let(:other_privilege) { create(:privilege, organization:, feature: create(:feature, organization:)) }

      it "locks that feature too, as its deletion writes the same removal" do
        expect(capture_sql { result }).to include(a_string_matching(/FROM "entitlement_features".*"entitlement_privileges".*"entitlement_subscription_feature_removals".* FOR SHARE\z/))
      end
    end
  end
end
