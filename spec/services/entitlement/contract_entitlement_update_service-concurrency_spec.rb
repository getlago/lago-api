# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementUpdateService, transaction: false do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:other_contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:feature) { create(:feature, organization:) }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max", value_type: "integer") }
  let(:locked) { Queue.new }
  let(:release) { Queue.new }

  before do
    privilege
    contract
    other_contract
  end

  # Frees a lock holder left waiting by a failed expectation.
  after { release << -> {} }

  def write(contract_id, value)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        described_class.call(
          contract: Contract.find(contract_id),
          entitlements_params: {feature.code => {privilege.code => value}}
        )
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

  # Holds the catalog plan row lock as a plan entitlement write does, until `release` receives the block to run before
  # the commit.
  def hold_plan_lock(catalog_plan_id)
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

  def full_write(contract_id, privilege_params)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        described_class.call(contract: Contract.find(contract_id), entitlements_params: {feature.code => privilege_params}, partial: false)
      end
    end
  end

  # Holds the feature row lock as a feature or privilege delete does, until `release` receives the block to run before
  # the commit.
  def hold_feature_lock(feature_id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActiveRecord::Base.transaction do
          Entitlement::Feature.lock.find(feature_id)
          locked << true
          release.pop.call
        end
      end
    end
  end

  describe "#call" do
    # Both writers must have read the contract entitlements before either inserts. Each one waits at the insert
    # for the other to arrive, for a bounded time, so a writer serialized behind the other does not hang.
    it "serializes two concurrent writes adding the same feature on one contract" do
      arrived = Queue.new

      allow(Entitlement::Entitlement).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
        arrived << true
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        sleep 0.05 while arrived.size < 2 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        original.call(*args, **kwargs)
      end

      results = [write(contract.id, 10), write(contract.id, 20)].map(&:value)

      expect(results).to all(be_success)
      expect(Entitlement::Entitlement.where(contract_id: contract.id, entitlement_feature_id: feature.id).count).to eq(1)
    end

    it "makes a write on the locked contract wait, and not a write on another contract" do
      holder = hold_contract_lock(contract.id)
      locked.pop

      other_writer = write(other_contract.id, 10)
      expect(other_writer.join(5)).to eq(other_writer)
      expect(other_writer.value).to be_success

      writer = write(contract.id, 20)
      expect(writer.join(0.5)).to be_nil

      release << -> {}
      holder.join
      expect(writer.value).to be_success
      expect(Entitlement::Entitlement.where(contract_id: contract.id, entitlement_feature_id: feature.id).count).to eq(1)
    end

    it "refuses a write waiting on a contract that the lock holder terminates" do
      holder = hold_contract_lock(contract.id)
      locked.pop

      writer = write(contract.id, 20)
      expect(writer.join(0.5)).to be_nil

      release << -> { Contract.where(id: contract.id).update_all(status: "terminated", terminated_at: Time.current) } # rubocop:disable Rails/SkipsModelValidations
      holder.join
      result = writer.value

      expect(result).not_to be_success
      expect(result.error.messages).to eq(base: ["contract_not_editable"])
      expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
    end

    context "with a catalog plan write holding the plan lock" do
      let(:new_feature) { create(:feature, organization:) }

      before do
        stub_const("Entitlement::Concerns::EntitlementLimitsConcern::MAX_ENTITLEMENTS", 1)
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:)
        new_feature
      end

      it "reads the baseline of the limits after the plan write" do
        holder = hold_plan_lock(catalog_plan.id)
        locked.pop

        writer = write(contract.id, 20)
        expect(writer.join(0.5)).to be_nil

        release << -> { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: new_feature) }
        holder.join
        result = writer.value

        # The plan write took the contract from 1 to 2 entitlements before the PATCH read its baseline.
        expect(result).to be_success
        expect(result.entitlements.map(&:code)).to match_array([feature.code, new_feature.code])
      end
    end

    context "with require_unapplied_features: true and a plan grant holding the plan lock" do
      let(:new_feature) { create(:feature, organization:) }

      before { new_feature }

      # The check reads the contract entitlements under the catalog plan lock: a plan grant committed while the
      # write waits makes the feature apply.
      it "refuses a grant of a feature that a plan grant committed while it waited" do
        holder = hold_plan_lock(catalog_plan.id)
        locked.pop

        writer = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            described_class.call(
              contract: Contract.find(contract.id),
              entitlements_params: {new_feature.code => {}},
              pinned: true,
              require_unapplied_features: true
            )
          end
        end
        expect(writer.join(0.5)).to be_nil

        release << -> { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: new_feature) }
        holder.join
        result = writer.value

        expect(result).not_to be_success
        expect(result.error.messages).to eq(feature: ["value_already_exist"])
        expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
      end
    end

    context "with a feature delete" do
      let(:contract_entitlements) { Entitlement::Entitlement.where(contract_id: contract.id, entitlement_feature_id: feature.id) }

      it "waits for a delete holding the feature lock and fails on the entry without writing" do
        holder = hold_feature_lock(feature.id)
        locked.pop

        writer = write(contract.id, 20)
        expect(writer.join(0.5)).to be_nil

        release << -> { Entitlement::FeatureDestroyService.call!(feature: Entitlement::Feature.find(feature.id)) }
        holder.join
        result = writer.value

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("feature_not_found")
        expect(result.failed_field).to eq(:"entitlements.#{feature.code}")
        expect(contract_entitlements.with_discarded).to be_empty
      end

      # The writer holds the feature lock when it reaches the insert, after it read the feature. The delete starts
      # there and must wait for the writer to commit, then discards what it wrote.
      it "makes a feature delete wait for a write that read the feature" do
        deleter = nil
        blocked = Queue.new

        allow(Entitlement::Entitlement).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
          deleter ||= Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              Entitlement::FeatureDestroyService.call(feature: Entitlement::Feature.find(feature.id))
            end
          end
          blocked << deleter.join(0.5).nil?
          original.call(*args, **kwargs)
        end

        writer = write(contract.id, 20)
        expect(writer.join(5)).to eq(writer)
        expect(deleter.join(5)).to eq(deleter)

        expect(blocked.pop(timeout: 1)).to be(true)
        expect(writer.value).to be_success
        expect(deleter.value).to be_success
        expect(contract_entitlements).to be_empty
        expect(contract_entitlements.with_discarded.count).to eq(1)
      end
    end

    context "with partial: false and a delete holding the feature lock" do
      let(:other_privilege) { create(:privilege, organization:, feature:, code: "other", value_type: "integer") }
      let(:removals) { Entitlement::SubscriptionFeatureRemoval.with_discarded.where(contract_id: contract.id) }

      before do
        plan_entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:)
        create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege:, value: "10")
        create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: other_privilege, value: "5")
        # With its own row, the write inserts nothing that references the feature, so only the feature lock makes it wait.
        contract_entitlement = create(:entitlement, :contract, organization:, contract:, feature:)
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: "15")
      end

      it "waits for a feature delete and fails on the entry without storing a removal" do
        holder = hold_feature_lock(feature.id)
        locked.pop

        writer = full_write(contract.id, {})
        expect(writer.join(0.5)).to be_nil

        release << -> { Entitlement::FeatureDestroyService.call!(feature: Entitlement::Feature.find(feature.id)) }
        holder.join
        result = writer.value

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("feature_not_found")
        expect(result.failed_field).to eq(:"entitlements.#{feature.code}")
        expect(removals).to be_empty
      end

      it "waits for a privilege delete and stores no removal for the deleted privilege" do
        holder = hold_feature_lock(feature.id)
        locked.pop

        writer = full_write(contract.id, {privilege.code => 20})
        expect(writer.join(0.5)).to be_nil

        release << -> { Entitlement::PrivilegeDestroyService.call!(privilege: Entitlement::Privilege.find(other_privilege.id)) }
        holder.join
        result = writer.value

        expect(result).to be_success
        expect(result.entitlements.sole.privileges.map { [it.code, it.value] }).to eq([[privilege.code, "20"]])
        expect(removals).to be_empty
      end
    end
  end
end
