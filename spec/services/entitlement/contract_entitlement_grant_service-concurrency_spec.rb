# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementGrantService, transaction: false do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature) { create(:feature, organization:, code: "beta_reports") }
  let(:privilege) { create(:privilege, organization:, feature:, code: "limit", value_type: "integer") }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  before do
    privilege
    contract
  end

  # Frees a lock holder left waiting by a failed expectation.
  after { release << -> {} }

  def grant(contract_id, value)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        described_class.call(contract: Contract.find(contract_id), feature_code: feature.code, values: [{privilege_code: privilege.code, value:}])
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

  # Holds the catalog plan row lock that a plan entitlement write takes, until `release` receives the block to run.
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
    it "grants the feature once when two grants run together" do
      holder = hold_contract_lock(contract.id)
      locked.pop

      writers = [grant(contract.id, 10), grant(contract.id, 20)]
      expect(writers.map { it.join(0.5) }).to eq([nil, nil])

      release << -> {}
      holder.join
      results = writers.map(&:value)

      expect(results.count(&:success?)).to eq(1)
      failure = results.find { !it.success? }
      expect(failure.error).to be_a(BaseService::ValidationFailure)
      expect(failure.error.codes).to eq(feature_code: ["value_already_exist"])
      expect(Entitlement::Entitlement.where(contract_id: contract.id).pluck(:entitlement_feature_id)).to eq([feature.id])
      expect(Entitlement::EntitlementValue.joins(:entitlement).where(entitlement: {contract_id: contract.id}).count).to eq(1)
    end

    it "waits for a plan grant holding the catalog plan lock, then refuses the feature and writes no contract row" do
      holder = hold_catalog_plan_lock(catalog_plan.id)
      locked.pop

      writer = grant(contract.id, 10)
      expect(writer.join(0.5)).to be_nil

      release << -> {
        Entitlement::PlanEntitlementsUpdateService.call!(
          organization:,
          plan: CatalogPlan.find(catalog_plan.id),
          entitlements_params: {feature.code => {privilege.code => 5}},
          partial: true
        )
      }
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.codes).to eq(feature_code: ["value_already_exist"])
      expect(Entitlement::Entitlement.where(catalog_plan_id: catalog_plan.id).pluck(:entitlement_feature_id)).to eq([feature.id])
      expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
    end
  end
end
