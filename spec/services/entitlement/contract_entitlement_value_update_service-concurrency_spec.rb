# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementValueUpdateService, transaction: false do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature) { create(:feature, organization:, code: "seats") }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max_admins", value_type: "integer") }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  let(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }

  before do
    create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege:, value: "3")
    contract
  end

  # Frees a lock holder left waiting by a failed expectation.
  after { release << -> {} }

  def pin(contract_id, value)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        described_class.call(contract: Contract.find(contract_id), feature_code: feature.code, privilege_code: privilege.code, value:)
      end
    end
  end

  # Holds the contract row lock in another connection until `release` receives the block to run before the commit.
  def hold_contract_lock(contract_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActiveRecord::Base.transaction do
          Contract.lock("FOR NO KEY UPDATE").find(contract_id)
          locked << true
          release.pop.call
        end
      end
    end
  end

  # Holds the catalog plan row lock that a plan entitlement delete takes, until `release` receives the block to run.
  def hold_catalog_plan_lock(catalog_plan_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActiveRecord::Base.transaction do
          CatalogPlan.lock("FOR NO KEY UPDATE").find(catalog_plan_id)
          locked << true
          release.pop.call
        end
      end
    end
  end

  describe "#call" do
    it "waits for a catalog plan entitlement delete, then fails with a feature not found and writes no contract row" do
      holder = hold_catalog_plan_lock(catalog_plan.id)
      locked.pop

      writer = pin(contract.id, 4)
      expect(writer.join(0.5)).to be_nil

      release << -> { Entitlement::PlanEntitlementDestroyService.call!(entitlement: Entitlement::Entitlement.find(plan_entitlement.id)) }
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("feature")
      expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
    end

    it "waits for a feature removal holding the contract lock, then fails with a feature not found and keeps the removal" do
      holder = hold_contract_lock(contract.id)
      locked.pop

      writer = pin(contract.id, 3)
      expect(writer.join(0.5)).to be_nil

      release << -> { Entitlement::ContractFeatureRemoveService.call!(contract: Contract.find(contract.id), feature_code: feature.code) }
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("feature")
      expect(Entitlement::SubscriptionFeatureRemoval.where(contract_id: contract.id).pluck(:entitlement_feature_id)).to eq([feature.id])
      expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
    end
  end
end
