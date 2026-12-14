# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::PlanEntitlementGrantService do
  # Plain lets: the thread examples run without a transaction, where shared records would stay uncommitted.
  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:feature) { create(:feature, organization:, code: "sso") }
  let(:privilege) { create(:privilege, organization:, feature:, code: "provider", value_type: "string") }

  describe "#call", :premium, transaction: false do
    let(:locked) { Queue.new }
    let(:release) { Queue.new }

    before do
      catalog_plan
      privilege
    end

    # Frees a lock holder left waiting by a failed expectation.
    after { release << ->(_) {} }

    def grant(value)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          described_class.call(
            plan: CatalogPlan.find(catalog_plan.id), feature_code: feature.code, values: [{privilege_code: privilege.code, value:}]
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

    def kept_values
      Entitlement::EntitlementValue.joins(:entitlement).where(entitlement_entitlements: {catalog_plan_id: catalog_plan.id}).pluck(:value)
    end

    # The plan lock serializes them: the second one finds the feature granted by the first one.
    it "grants the feature once when two grants run at the same time" do
      results = [grant("okta"), grant("google")].map(&:value)

      expect(results.count(&:success?)).to eq(1)
      failure = results.find { !it.success? }
      expect(failure.error).to be_a(BaseService::ValidationFailure)
      expect(failure.error.codes).to eq(feature_code: ["value_already_exist"])
      expect(Entitlement::Entitlement.where(catalog_plan_id: catalog_plan.id).count).to eq(1)
      expect(kept_values).to contain_exactly(be_in(["okta", "google"]))
    end

    it "makes a grant wait for the plan lock, then refuses the feature granted meanwhile" do
      holder = hold_plan_lock
      locked.pop

      writer = grant("google")
      expect(writer.join(0.5)).to be_nil

      release << ->(_) {
        entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:)
        create(:entitlement_value, organization:, entitlement:, privilege:, value: "okta")
      }
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error.codes).to eq(feature_code: ["value_already_exist"])
      expect(kept_values).to eq(["okta"])
    end

    it "answers not found feature when the feature is discarded while the grant waits for the lock" do
      holder = hold_plan_lock
      locked.pop

      writer = grant("okta")
      expect(writer.join(0.5)).to be_nil

      release << ->(_) { Entitlement::Feature.find(feature.id).discard! }
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("feature")
      expect(Entitlement::Entitlement.unscoped.where(catalog_plan_id: catalog_plan.id).count).to eq(0)
    end
  end
end
