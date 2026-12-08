# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::PlanEntitlementValueUpdateService do
  # Plain lets: the thread examples run without a transaction, where shared records would stay uncommitted.
  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:feature) { create(:feature, organization:) }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max", value_type: "integer") }
  let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }

  describe "#call", :premium, transaction: false do
    let(:locked) { Queue.new }
    let(:release) { Queue.new }

    before do
      privilege
      entitlement
    end

    # Frees a lock holder left waiting by a failed expectation.
    after { release << ->(_) {} }

    def write(value)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          described_class.call(
            plan: CatalogPlan.find(catalog_plan.id), feature_code: feature.code, privilege_code: privilege.code, value:
          )
        end
      end
    end

    # Holds the catalog plan row lock in another connection until `release` receives the block to run before the commit.
    def hold_plan_lock
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            locked_plan = CatalogPlan.lock("FOR NO KEY UPDATE").find(catalog_plan.id)
            locked << true
            release.pop.call(locked_plan)
          end
        end
      end
    end

    # The plan lock serializes them: the second one reads the value the first one created, and updates it.
    it "leaves one kept value after two concurrent writes of a missing value" do
      results = [write(10), write(20)].map(&:value)

      expect(results).to all(be_success)
      values = Entitlement::EntitlementValue.where(entitlement_entitlement_id: entitlement.id).pluck(:value)
      expect(values).to contain_exactly(be_in(["10", "20"]))
    end

    it "makes a write wait for the plan lock, then creates the value" do
      holder = hold_plan_lock
      locked.pop

      writer = write(20)
      expect(writer.join(0.5)).to be_nil

      release << ->(_) {}
      holder.join

      expect(writer.value).to be_success
      expect(Entitlement::EntitlementValue.where(entitlement_entitlement_id: entitlement.id).pluck(:value)).to eq(["20"])
    end

    it "answers not found feature when the entitlement is discarded while the write waits for the lock" do
      holder = hold_plan_lock
      locked.pop

      writer = write(20)
      expect(writer.join(0.5)).to be_nil

      release << ->(_) { Entitlement::Entitlement.find(entitlement.id).discard! }
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("feature")
      expect(Entitlement::EntitlementValue.unscoped.where(entitlement_entitlement_id: entitlement.id).count).to eq(0)
      expect(Entitlement::Entitlement.where(catalog_plan_id: catalog_plan.id).count).to eq(0)
    end

    it "answers not found feature when the feature is discarded while the write waits for the lock" do
      holder = hold_plan_lock
      locked.pop

      writer = write(20)
      expect(writer.join(0.5)).to be_nil

      release << ->(_) { Entitlement::Feature.find(feature.id).discard! }
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("feature")
      expect(Entitlement::EntitlementValue.unscoped.where(entitlement_entitlement_id: entitlement.id).count).to eq(0)
    end

    it "answers value_already_exist on privilege when the insert hits the value unique index" do
      # The concurrent writer inserts its row after this one read the entitlement values.
      allow(Entitlement::EntitlementValue).to receive(:new).and_wrap_original do |original, *args, **attributes|
        original.call(*args, **attributes).save!
        original.call(*args, **attributes)
      end

      result = write(10).value

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(privilege: ["value_already_exist"])
      expect(Entitlement::EntitlementValue.where(entitlement_entitlement_id: entitlement.id).count).to eq(0)
    end
  end
end
