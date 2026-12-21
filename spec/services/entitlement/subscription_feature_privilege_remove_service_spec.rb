# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::SubscriptionFeaturePrivilegeRemoveService do
  subject(:result) { described_class.call(owner: subscription, feature_code:, privilege_code:) }

  # let, not let_it_be: the concurrency examples commit their rows and empty the tables.
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:) }
  let(:feature) { create(:feature, organization:, code: "test_feature") }
  let(:privilege) { create(:privilege, feature:, code: "max") }
  let(:feature_code) { feature.code }
  let(:privilege_code) { privilege.code }

  describe "#call", :premium do
    context "when subscription is nil" do
      let(:subscription) { nil }

      it "returns not found failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("subscription")
      end
    end

    context "when feature is not found" do
      let(:feature_code) { "nonexistent_feature" }

      it "returns not found failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("feature")
      end
    end

    context "when privilege is not found" do
      let(:privilege_code) { "nonexistent_privilege" }

      it "returns not found failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("privilege")
      end
    end

    context "when privilege is not on subscription or plan" do
      before { privilege }

      it "succeeds and returns feature code" do
        expect(result).to be_success
        expect(result.feature_code).to eq(feature_code)
        expect(result.privilege_code).to eq(privilege_code)
      end

      it "does not create subscription feature removal" do
        expect { result }.not_to change(subscription.entitlement_removals, :count)
      end

      it "sends webhook" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("subscription.updated", subscription)
      end

      it "produces an activity log" do
        result
        expect(Utils::ActivityLog).to have_produced("subscription.updated").after_commit.with(subscription)
      end
    end

    context "when privilege is on plan but not on subscription" do
      let(:plan_entitlement) { create(:entitlement, feature:, plan:) }
      let(:plan_value) { create(:entitlement_value, entitlement: plan_entitlement, value: 100, privilege:) }

      before { plan_value }

      it "creates a subscription privilege removal" do
        expect { result }.to change(subscription.entitlement_removals.where(privilege:), :count).from(0).to(1)

        expect(result).to be_success

        removal = subscription.entitlement_removals.sole
        expect(removal.organization).to eq(organization)
        expect(removal.privilege).to eq(privilege)
      end

      context "when privilege is already removed" do
        it "succeeds" do
          create(:subscription_feature_removal, subscription:, privilege:)
          expect { result }.not_to change(subscription.entitlement_removals.where(privilege:), :count)
          expect(result).to be_success
        end
      end
    end

    context "when the plan grants the feature without a value for the privilege" do
      before do
        privilege
        create(:entitlement, feature:, plan:)
      end

      it "still stores a subscription privilege removal" do
        expect { result }.to change(subscription.entitlement_removals.where(privilege:), :count).from(0).to(1)
        expect(result).to be_success
      end
    end

    context "when privilege is on subscription" do
      let(:subscription_entitlement) { create(:entitlement, feature:, subscription:, plan: nil) }
      let(:entitlement_value) { create(:entitlement_value, entitlement: subscription_entitlement, privilege:, value: "10", updated_at: 1.day.ago) }

      before do
        entitlement_value
      end

      it "succeeds and returns feature code" do
        expect(result).to be_success
        expect(result.feature_code).to eq(feature_code)
        expect(result.privilege_code).to eq(privilege_code)
      end

      it "soft deletes the entitlement values" do
        expect { result }.to change { entitlement_value.reload.deleted_at }.from(nil)
        expect(entitlement_value.updated_at).to eq(entitlement_value.deleted_at)
      end

      it "sets updated_at on the discarded entitlement values" do
        freeze_time do
          result

          expect(entitlement_value.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
        end
      end

      it "does not discards the subscription entitlement" do
        expect { result }.not_to change { subscription_entitlement.reload.discarded? }
      end
    end

    context "when another connection holds the subscription lock", transaction: false do
      let(:plan_entitlement) { create(:entitlement, feature:, plan:) }
      let(:locked) { Queue.new }
      let(:release) { Queue.new }

      before do
        subscription
        privilege
        plan_entitlement
      end

      # Frees the lock holder left waiting by a failed expectation.
      after { release << -> {} }

      it "waits for the lock, then removes the privilege and the value written under it" do
        holder = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.transaction do
              Subscription.lock("FOR NO KEY UPDATE").find(subscription.id)
              locked << true
              release.pop.call
            end
          end
        end
        locked.pop

        remover = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            described_class.call(owner: Subscription.find(subscription.id), feature_code:, privilege_code:)
          end
        end
        expect(remover.join(0.5)).to be_nil

        # The holder commits an entitlement value that the remover can only see once it has the lock.
        release << lambda {
          sub_entitlement = create(:entitlement, organization:, feature:, subscription:, plan: nil)
          create(:entitlement_value, entitlement: sub_entitlement, privilege:, value: "10")
        }
        holder.join

        expect(remover.value).to be_success
        expect(Entitlement::EntitlementValue.unscoped.where(entitlement_privilege_id: privilege.id).sole.deleted_at).to be_present
        expect(Entitlement::SubscriptionFeatureRemoval.where(subscription:, privilege:).count).to eq(1)
      end
    end

    context "when the feature or the privilege is deleted while the removal waits for it", transaction: false do
      let(:locked) { Queue.new }
      let(:release) { Queue.new }

      # Committed before the threads start, which only read them.
      before do
        privilege
        create(:entitlement, feature:, plan:)
        subscription
      end

      # Frees the lock holder left waiting by a failed expectation.
      after { release << true }

      def remove_while_deleting(resource)
        deleter = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.transaction do
              yield(Entitlement::Feature.lock.find(feature.id))
              locked << true
              release.pop
            end
          end
        end
        locked.pop

        remover = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            described_class.call(owner: Subscription.find(subscription.id), feature_code:, privilege_code:)
          end
        end
        # The removal found the feature and the privilege before the delete committed, then waits on the feature lock.
        expect(remover.join(0.5)).to be_nil

        release << true
        deleter.join

        expect(remover.value.error.resource).to eq(resource)
        expect(Entitlement::SubscriptionFeatureRemoval.unscoped.where(subscription_id: subscription.id)).to be_empty
        expect(SendWebhookJob).not_to have_been_enqueued.with("subscription.updated", anything)
      end

      it "fails with a feature not found when the feature is deleted, and stores no removal" do
        remove_while_deleting("feature") { |feature| feature.discard! }
      end

      it "fails with a privilege not found when the privilege is deleted, and stores no removal" do
        remove_while_deleting("privilege") { Entitlement::Privilege.find(privilege.id).discard! }
      end
    end

    context "when the privilege is deleted while the removal holds its feature", transaction: false do
      before do
        privilege
        create(:entitlement, feature:, plan:)
        subscription
      end

      # The removal holds the feature lock when it stores the removal. The privilege delete starts there and must
      # wait for the removal to commit, then discards the removal it stored.
      it "makes the delete wait, then discards the removal" do
        privilege_id = privilege.id
        deleter = nil
        blocked = Queue.new

        allow(Entitlement::SubscriptionFeatureRemoval).to receive(:insert_all).and_wrap_original do |original, *args, **kwargs|
          deleter ||= Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              Entitlement::PrivilegeDestroyService.call(privilege: Entitlement::Privilege.find(privilege_id))
            end
          end
          blocked << deleter.join(0.5).nil?
          original.call(*args, **kwargs)
        end

        remover = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            described_class.call(owner: Subscription.find(subscription.id), feature_code:, privilege_code:)
          end
        end
        expect(remover.join(5)).to eq(remover)
        expect(deleter.join(5)).to eq(deleter)

        expect(blocked.pop(timeout: 1)).to be(true)
        expect(remover.value).to be_success
        expect(deleter.value).to be_success
        expect(Entitlement::SubscriptionFeatureRemoval.unscoped.where(subscription_id: subscription.id).sole).to be_discarded
      end
    end
  end
end
