# frozen_string_literal: true

require "rails_helper"

RSpec.describe Charges::DestroyChildrenService do
  subject(:destroy_service) { described_class.new(charge) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:billable_metric, refind: true) { create(:billable_metric) }
  let_it_be(:plan, refind: true) { create(:plan, organization:) }

  before_all do
    create_default(:customer)
  end

  let(:charge) { create(:standard_charge, :deleted, plan:, billable_metric:) }
  let(:charge_parent_id) { charge.id }
  let(:child_charge) do
    create(
      :standard_charge,
      plan_id: child_plan.id,
      parent_id: charge_parent_id,
      billable_metric_id: billable_metric.id,
      properties: {amount: "300"}
    )
  end

  let_it_be(:parent_id, refind: true) { plan.id }
  let_it_be(:child_plan, refind: true) { create(:plan, organization:, parent_id:) }
  let_it_be(:subscription, refind: true) { create(:subscription, plan: child_plan) }

  before do
    child_charge
    subscription
  end

  describe "#call" do
    it "soft deletes the charge" do
      freeze_time do
        expect { destroy_service.call }.to change(Charge, :count).by(-1)
          .and change { child_charge.reload.deleted_at }.from(nil).to(Time.current)
      end
    end

    it "does not touch plan" do
      freeze_time do
        expect { destroy_service.call }.not_to change { child_plan.reload.updated_at }
      end
    end

    # The API destroys the parent charge with notify_plan_update: true, then the job cascades it to the children.
    context "when the parent charge is destroyed through the API" do
      let(:charge) { create(:standard_charge, plan:, billable_metric:) }

      it "notifies the parent plan once and never the child plan" do
        Charges::DestroyService.call!(charge:, notify_plan_update: true)
        destroy_service.call

        expect(child_charge.reload).to be_discarded
        expect(SendWebhookJob).to have_been_enqueued.with("plan.updated", plan).exactly(:once)
        expect(SendWebhookJob).not_to have_been_enqueued.with("plan.updated", child_plan)
        expect(Utils::ActivityLog).to have_received(:produce).with(plan, "plan.updated", any_args).once
        expect(Utils::ActivityLog).not_to have_received(:produce).with(child_plan, "plan.updated", any_args)
      end
    end

    context "when charge is not found" do
      let(:charge) { nil }
      let(:child_charge) { nil }

      it "returns an empty result" do
        result = destroy_service.call

        expect(result).to be_success
        expect(result.charge).to be_nil
      end
    end

    context "when charge is not deleted" do
      let(:charge) { create(:standard_charge, plan:, billable_metric:) }

      it "returns an empty result" do
        result = destroy_service.call

        expect(result).to be_success
        expect(result.charge).to be_nil
      end
    end
  end
end
