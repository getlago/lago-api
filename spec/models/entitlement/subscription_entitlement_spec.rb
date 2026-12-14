# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::SubscriptionEntitlement do
  describe "initialization" do
    it "creates an instance with no attributes" do
      entitlement = described_class.new

      expect(entitlement.organization_id).to be_nil
      expect(entitlement.entitlement_feature_id).to be_nil
      expect(entitlement.code).to be_nil
      expect(entitlement.name).to be_nil
      expect(entitlement.description).to be_nil
      expect(entitlement.plan_entitlement_id).to be_nil
      expect(entitlement.sub_entitlement_id).to be_nil
      expect(entitlement.plan_id).to be_nil
      expect(entitlement.subscription_id).to be_nil
      expect(entitlement.ordering_date).to be_nil
      expect(entitlement.privileges).to be_nil
    end
  end

  describe "ActiveModel compliance" do
    it "includes ActiveModel::Attributes" do
      expect(described_class.ancestors).to include(ActiveModel::Model)
      expect(described_class.ancestors).to include(ActiveModel::Attributes)
    end
  end

  describe ".for_subscription" do
    let(:organization) { create(:organization) }
    let(:parent) { create(:plan, organization:) }
    let(:subscription) { create(:subscription, organization:, plan: create(:plan, parent:)) }

    it "returns the result from SubscriptionEntitlementQuery" do
      allow(Entitlement::SubscriptionEntitlementQuery).to receive(:call).with(
        organization: subscription.organization,
        filters: {subscription_id: subscription.id, plan_id: parent.id}
      ).and_return("works")

      result = described_class.for_subscription(subscription)

      expect(result).to eq("works")
    end
  end

  describe ".for_contract" do
    let(:organization) { create(:organization) }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }

    it "returns the result from SubscriptionEntitlementQuery with the contract" do
      entitlement = described_class.new(code: "seats")
      allow(Entitlement::SubscriptionEntitlementQuery).to receive(:call).with(
        organization: contract.organization,
        filters: {contract_id: contract.id, catalog_plan_id: catalog_plan.id, entitlement_feature_ids: nil}
      ).and_return([entitlement])

      result = described_class.for_contract(contract)

      expect(result).to eq([entitlement])
      expect(entitlement.contract).to eq(contract)
    end
  end

  describe ".granting_entitlements" do
    let(:organization) { create(:organization) }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }
    let(:seats) { create(:feature, organization:) }
    let(:sso) { create(:feature, organization:) }
    let(:storage) { create(:feature, organization:) }
    let(:discarded) { create(:feature, organization:) }
    let(:seats_plan_row) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }
    let(:storage_contract_row) { create(:entitlement, :contract, organization:, contract:, feature: storage) }

    context "with a catalog plan" do
      before do
        seats_plan_row
        storage_contract_row
        # The contract overrides seats: the catalog plan row still grants it.
        create(:entitlement, :contract, organization:, contract:, feature: seats)
        # The contract removed sso.
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso)
        create(:subscription_feature_removal, :contract, organization:, contract:, feature: sso)
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: discarded)
        discarded.discard!
        # Rows of another catalog plan and another contract.
        create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: storage)
        other_contract = create(:contract, organization:, customer: contract.customer, catalog_plan:)
        create(:entitlement, :contract, organization:, contract: other_contract, feature: sso)
      end

      it "returns the row granting each feature that applies to the contract, as the contract read does" do
        expect(described_class.granting_entitlements(contract)).to match_array([seats_plan_row, storage_contract_row])
        expect(described_class.for_contract(contract).map { it.plan_entitlement_id || it.sub_entitlement_id })
          .to match_array([seats_plan_row.id, storage_contract_row.id])
      end
    end

    context "with a contract without a catalog plan" do
      let(:catalog_plan) { nil }

      before do
        storage_contract_row
        create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: seats)
      end

      it "returns only the contract rows" do
        expect(described_class.granting_entitlements(contract)).to eq([storage_contract_row])
      end
    end
  end

  describe ".for_contract_entitlements" do
    let(:organization) { create(:organization) }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }
    let(:seats) { create(:feature, organization:) }
    let(:sso) { create(:feature, organization:) }
    let(:storage) { create(:feature, organization:) }
    let(:seats_row) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats) }
    let(:sso_row) { create(:entitlement, :contract, organization:, contract:, feature: sso) }

    before { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: storage) }

    it "returns the entitlements of the given rows only, in their order" do
      result = described_class.for_contract_entitlements(contract, [sso_row, seats_row])

      expect(result.map(&:entitlement_feature_id)).to eq([sso.id, seats.id])
      expect(result.map(&:contract)).to all(eq(contract))
    end

    it "returns an empty list without rows" do
      expect(described_class.for_contract_entitlements(contract, [])).to eq([])
    end
  end

  describe ".for_contract_feature" do
    let(:organization) { create(:organization) }
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }
    let(:feature) { create(:feature, organization:) }
    let(:other_feature) { create(:feature, organization:) }
    let(:entitlement) { described_class.new(code: feature.code, entitlement_feature_id: feature.id) }
    let(:other_entitlement) { described_class.new(code: other_feature.code, entitlement_feature_id: other_feature.id) }

    before do
      allow(Entitlement::SubscriptionEntitlementQuery).to receive(:call).with(
        organization: contract.organization,
        filters: {contract_id: contract.id, catalog_plan_id: catalog_plan.id, entitlement_feature_ids: nil}
      ).and_return(entitlements)
    end

    context "when the contract has the feature" do
      let(:entitlements) { [other_entitlement, entitlement] }

      it "returns the entitlement of that feature" do
        expect(described_class.for_contract_feature(contract, feature)).to eq(entitlement)
      end
    end

    context "when the feature does not apply to the contract" do
      let(:entitlements) { [other_entitlement] }

      it "returns nil" do
        expect(described_class.for_contract_feature(contract, feature)).to be_nil
      end
    end
  end

  describe "#removed_privileges" do
    it "is empty by default" do
      expect(described_class.new.removed_privileges).to eq([])
    end

    it "returns the assigned privileges and leaves them out of the hash" do
      privilege = Entitlement::SubscriptionEntitlementPrivilege.new(code: "max")
      entitlement = described_class.new(code: "seats", privileges: [])
      entitlement.removed_privileges = [privilege]

      expect(entitlement.removed_privileges).to eq([privilege])
      expect(entitlement.to_h).to eq({
        "organization_id" => nil, "entitlement_feature_id" => nil, "code" => "seats", "name" => nil,
        "description" => nil, "plan_entitlement_id" => nil, "sub_entitlement_id" => nil, "plan_id" => nil,
        "subscription_id" => nil, "ordering_date" => nil, "privileges" => {}
      })
    end
  end

  describe "#values_with_removed" do
    let(:privilege) { Entitlement::SubscriptionEntitlementPrivilege.new(code: "max") }

    it "defaults to the privileges" do
      expect(described_class.new(privileges: [privilege]).values_with_removed).to eq([privilege])
      expect(described_class.new.values_with_removed).to eq([])
    end

    it "returns the assigned values" do
      removed = Entitlement::SubscriptionEntitlementPrivilege.new(code: "reset")
      entitlement = described_class.new(privileges: [privilege])
      entitlement.values_with_removed = [removed, privilege]

      expect(entitlement.values_with_removed).to eq([removed, privilege])
    end
  end

  describe "#to_h" do
    it "returns a hash" do
      privilege = Entitlement::SubscriptionEntitlementPrivilege.new(code: "max")
      entitlement = described_class.new(code: "seats", privileges: [privilege])
      hash = entitlement.to_h
      expect(hash).to be_a(HashWithIndifferentAccess)
      expect(hash[:privileges].values).to all be_a(HashWithIndifferentAccess)
      expect(hash[:privileges].keys).to eq ["max"]

      entitlement = described_class.new(code: "seats")
      hash = entitlement.to_h

      expect(hash).to be_a(HashWithIndifferentAccess)
      expect(hash[:privileges]).to eq({})
    end
  end
end
