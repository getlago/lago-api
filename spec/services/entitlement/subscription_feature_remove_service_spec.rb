# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::SubscriptionFeatureRemoveService do
  subject(:result) { described_class.call(owner: subscription, feature_code:) }

  # let, not let_it_be: the concurrency examples commit their rows and empty the tables.
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:) }
  let(:feature) { create(:feature, organization:, code: "test_feature") }
  let(:feature_code) { feature.code }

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

    context "when feature is not on subscription or plan" do
      before { feature }

      it "succeeds and returns feature code" do
        expect(result).to be_success
        expect(result.feature_code).to eq(feature_code)
      end

      it "does not create subscription feature removal" do
        expect { result }.not_to change(Entitlement::SubscriptionFeatureRemoval, :count)
      end

      it "sends webhook" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("subscription.updated", subscription)
      end

      it "produces an activity log" do
        result
        expect(Utils::ActivityLog).to have_produced("subscription.updated").after_commit.with(subscription)
      end
    end

    context "when feature is on plan but not on subscription" do
      let(:plan_entitlement) { create(:entitlement, feature:, plan:) }

      before { plan_entitlement }

      it "creates a subscription feature removal" do
        expect { result }.to change(organization.subscription_feature_removals, :count).by(1)

        expect(result).to be_success

        removal = Entitlement::SubscriptionFeatureRemoval.last
        expect(removal.organization).to eq(organization)
        expect(removal.subscription).to eq(subscription)
        expect(removal.feature).to eq(feature)
      end

      context "when the feature is already removed" do
        it "succeeds" do
          create(:subscription_feature_removal, subscription:, feature:)
          expect { result }.not_to change(subscription.entitlement_removals.where(feature:), :count)
          expect(result).to be_success
        end
      end
    end

    context "when feature is on subscription" do
      let(:subscription_entitlement) { create(:entitlement, feature:, subscription:, plan: nil) }
      let(:privilege) { create(:privilege, feature:, code: "max", value_type: "integer") }
      let(:entitlement_value) { create(:entitlement_value, entitlement: subscription_entitlement, privilege:, value: "10", updated_at: 1.day.ago) }

      before do
        entitlement_value
        subscription_entitlement.reload
      end

      it "succeeds and returns feature code" do
        expect(result).to be_success
        expect(result.feature_code).to eq(feature_code)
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

      it "discards the subscription entitlement" do
        expect { result }.to change { subscription_entitlement.reload.discarded? }.from(false).to(true)
      end

      context "when feature is also on plan" do
        let(:privilege2) { create(:privilege, feature:, code: "max_admin", value_type: "integer") }
        let(:plan_entitlement) { create(:entitlement, feature:, plan:) }
        let(:plan_entitlement_value2) { create(:entitlement_value, privilege: privilege2, entitlement: plan_entitlement, value: "10") }
        let(:privilege_removal) { create(:subscription_feature_removal, privilege: privilege2, subscription:, updated_at: 1.day.ago) }

        before do
          plan_entitlement_value2
          privilege_removal
        end

        it "creates a subscription feature removal" do
          expect { result }.to change(organization.subscription_feature_removals.where(feature:), :count).by(1)

          removal = organization.subscription_feature_removals.order(created_at: :desc).first
          expect(removal.organization).to eq(organization)
          expect(removal.subscription).to eq(subscription)
          expect(removal.feature).to eq(feature)
        end

        it "soft deletes the entitlement values and discards entitlement" do
          expect { result }.to change { entitlement_value.reload.deleted_at }.from(nil)
            .and change { subscription_entitlement.reload.discarded? }.from(false).to(true)
        end

        it "cleans up existing privilege removals" do
          expect { result }.to change { privilege_removal.reload.discarded? }.from(false).to(true)
          expect(privilege_removal.updated_at).to eq(privilege_removal.deleted_at)
        end

        it "sets updated_at on the discarded privilege removals" do
          freeze_time do
            result

            expect(privilege_removal.reload).to have_attributes(deleted_at: Time.current, updated_at: Time.current)
          end
        end
      end

      context "when plan has parent plan with the feature" do
        let(:parent_plan) { create(:plan, organization:) }
        let(:child_plan) { create(:plan, organization:, parent: parent_plan) }
        let(:subscription) { create(:subscription, organization:, customer:, plan: child_plan) }
        let(:parent_entitlement) { create(:entitlement, feature:, plan: parent_plan) }
        let(:subscription_entitlement) { create(:entitlement, feature:, subscription:, plan: nil) }

        before do
          parent_entitlement
          entitlement_value
          subscription_entitlement.reload
        end

        it "creates a subscription feature removal" do
          expect { result }.to change(Entitlement::SubscriptionFeatureRemoval, :count).by(1)

          removal = Entitlement::SubscriptionFeatureRemoval.last
          expect(removal.organization).to eq(organization)
          expect(removal.subscription).to eq(subscription)
          expect(removal.feature).to eq(feature)
        end
      end
    end

    context "when another connection holds the subscription lock", transaction: false do
      let(:plan_entitlement) { create(:entitlement, feature:, plan:) }
      let(:locked) { Queue.new }
      let(:release) { Queue.new }

      before do
        subscription
        plan_entitlement
      end

      # Frees the lock holder left waiting by a failed expectation.
      after { release << -> {} }

      it "waits for the lock, then removes the feature and the entitlement written under it" do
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
            described_class.call(owner: Subscription.find(subscription.id), feature_code:)
          end
        end
        expect(remover.join(0.5)).to be_nil

        # The holder commits an entitlement that the remover can only see once it has the lock.
        release << -> { create(:entitlement, organization:, feature:, subscription:, plan: nil) }
        holder.join

        expect(remover.value).to be_success
        expect(Entitlement::Entitlement.unscoped.where(subscription_id: subscription.id, entitlement_feature_id: feature.id).sole).to be_discarded
        expect(Entitlement::SubscriptionFeatureRemoval.where(subscription:, feature:).count).to eq(1)
      end
    end

    context "when the feature is deleted while the removal waits for it", transaction: false do
      let(:locked) { Queue.new }
      let(:release) { Queue.new }

      # Committed before the threads start, which only read them.
      before do
        create(:entitlement, feature:, plan:)
        subscription
      end

      # Frees the lock holder left waiting by a failed expectation.
      after { release << true }

      it "fails with a feature not found, stores no removal and sends nothing" do
        deleter = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.transaction do
              Entitlement::Feature.lock.find(feature.id).discard!
              locked << true
              release.pop
            end
          end
        end
        locked.pop

        remover = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            described_class.call(owner: Subscription.find(subscription.id), feature_code:)
          end
        end
        # The removal found the feature before the delete committed, then waits on its lock.
        expect(remover.join(0.5)).to be_nil

        release << true
        deleter.join

        expect(remover.value.error.resource).to eq("feature")
        expect(Entitlement::SubscriptionFeatureRemoval.unscoped.where(subscription_id: subscription.id)).to be_empty
        expect(SendWebhookJob).not_to have_been_enqueued.with("subscription.updated", anything)
      end
    end

    context "when the feature is deleted while the removal holds it", transaction: false do
      before do
        create(:entitlement, feature:, plan:)
        subscription
      end

      # The removal holds the feature lock when it stores the removal. The delete starts there and must wait for the
      # removal to commit, then discards the removal it stored.
      it "makes the delete wait, then discards the removal" do
        feature_id = feature.id
        deleter = nil
        blocked = Queue.new

        allow(Entitlement::SubscriptionFeatureRemoval).to receive(:insert_all).and_wrap_original do |original, *args, **kwargs|
          deleter ||= Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              Entitlement::FeatureDestroyService.call(feature: Entitlement::Feature.find(feature_id))
            end
          end
          blocked << deleter.join(0.5).nil?
          original.call(*args, **kwargs)
        end

        remover = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            described_class.call(owner: Subscription.find(subscription.id), feature_code:)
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
