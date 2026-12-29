# frozen_string_literal: true

require "rails_helper"

RSpec.describe Plans::PrepareDestroyService do
  subject(:prepare_destroy_service) { described_class.new(plan:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }
  let_it_be(:plan) { create(:plan, organization:, amount_cents: 0) }

  describe "#call" do
    it "sets pending_deletion to true" do
      expect { prepare_destroy_service.call }.to change { plan.reload.pending_deletion }
        .from(false).to(true)
    end

    it "enqueues a Plans::DestroyJob after the commit" do
      expect { prepare_destroy_service.call }.to have_enqueued_job_after_commit(Plans::DestroyJob).with(plan)
      expect(SendWebhookJob).to have_been_enqueued.with("plan.deleted", plan)
    end

    it "returns plan in the result" do
      result = prepare_destroy_service.call
      expect(result.plan).to eq(plan)
    end

    context "when an agent storefront sells the plan" do
      before { create(:agent_storefront_integration, organization:).update!(plans: [{plan_code: plan.code}]) }

      it "refuses and keeps the plan" do
        result = prepare_destroy_service.call

        expect(result.error.code).to eq("plan_sold_by_agent_storefront")
        expect(plan.reload.pending_deletion).to be(false)
        expect(Plans::DestroyJob).not_to have_been_enqueued
      end

      context "with an override of the plan" do
        subject(:prepare_destroy_service) { described_class.new(plan: child) }

        let(:child) { create(:plan, organization:, parent: plan, code: plan.code) }

        it "deletes the override" do
          expect(prepare_destroy_service.call).to be_success
          expect(child.reload.pending_deletion).to be(true)
        end
      end
    end

    context "when the plan has children" do
      let(:child) { create(:plan, organization:, parent: plan, updated_at: 1.day.ago) }

      before { child }

      it "marks the children as pending deletion" do
        freeze_time do
          expect { prepare_destroy_service.call }.to change { child.reload.pending_deletion }.from(false).to(true)
            .and change(child, :updated_at).to(Time.current)
        end
      end
    end

    context "when plan is not found" do
      let(:plan) { nil }

      it "returns an error" do
        result = prepare_destroy_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("plan_not_found")
      end
    end
  end
end
