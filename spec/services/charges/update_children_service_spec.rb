# frozen_string_literal: true

require "rails_helper"

RSpec.describe Charges::UpdateChildrenService do
  subject(:update_service) do
    described_class.new(
      charge:,
      params:,
      old_parent_attrs:,
      old_parent_applied_pricing_unit_attrs:,
      child_ids:
    )
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:billable_metric, refind: true) { create(:billable_metric) }
  let_it_be(:plan, refind: true) { create(:plan, organization:) }
  let_it_be(:parent_id, refind: true) { plan.id }
  let_it_be(:child_plan, refind: true) { create(:plan, organization:, parent_id:) }
  let(:old_parent_attrs) { charge&.attributes }
  let(:charge_parent_id) { charge.id }
  let(:child_ids) { [child_charge&.id] }
  let(:child_charge) do
    create(
      :standard_charge,
      plan_id: child_plan.id,
      parent_id: charge_parent_id,
      billable_metric_id: billable_metric.id,
      properties: {amount: "300"}
    )
  end
  let(:params) do
    {
      id: charge&.id,
      billable_metric_id: billable_metric.id,
      charge_model: "standard",
      pay_in_advance: true,
      prorated: true,
      invoiceable: false,
      properties: {
        amount: "400"
      },
      applied_pricing_unit: {conversion_rate: 2.5}
      # Filter cascade is no longer routed through this service — it goes
      # via per-filter ChargeFilters::CascadeJob (see
      # Charges::CascadeUpdatable / Plans::UpdateService).
    }
  end
  let(:old_parent_applied_pricing_unit_attrs) { charge&.applied_pricing_unit&.attributes }
  let(:charge) do
    create(
      :standard_charge,
      plan:,
      billable_metric:,
      amount_currency: "USD",
      properties: {
        amount: "300"
      }
    )
  end

  before do
    charge && create(:applied_pricing_unit, pricing_unitable: charge, conversion_rate: 1.1)
    child_charge && create(:applied_pricing_unit, pricing_unitable: child_charge, conversion_rate: 1.1)
  end

  describe "#call" do
    context "when charge is not found" do
      let(:charge) { nil }
      let(:child_charge) { nil }

      it "returns an empty result" do
        result = update_service.call

        expect(result).to be_success
        expect(result.charge).to be_nil
      end
    end

    context "when charge has children that has not been modified" do
      it "cascades charge-level changes to the child" do
        update_service.call

        expect(child_charge.reload).to have_attributes(
          properties: {"amount" => "400"}
        )
        expect(child_charge.applied_pricing_unit.conversion_rate).to eq 2.5
      end

      # The API updates the parent charge with notify_plan_update: true, then the job cascades it to the children.
      it "notifies the parent plan once and never the child plan" do
        old_parent_attrs
        old_parent_applied_pricing_unit_attrs
        # The metric of the parent charge does not allow proration; the cascade does not check it.
        Charges::UpdateService.call!(charge:, params: params.except(:prorated), notify_plan_update: true)
        update_service.call

        expect(child_charge.reload.properties).to eq({"amount" => "400"})
        expect(SendWebhookJob).to have_been_enqueued.with("plan.updated", plan).exactly(:once)
        expect(SendWebhookJob).not_to have_been_enqueued.with("plan.updated", child_plan)
        expect(Utils::ActivityLog).to have_received(:produce).with(plan, "plan.updated", any_args).once
        expect(Utils::ActivityLog).not_to have_received(:produce).with(child_plan, "plan.updated", any_args)
      end

      it "does not touch plan" do
        freeze_time do
          expect { update_service.call }.not_to change { child_plan.reload.updated_at }
        end
      end

      it "does not cascade filters via this service" do
        # Filters are cascaded via ChargeFilters::CascadeJob, not here.
        allow(ChargeFilters::CreateOrUpdateBatchService).to receive(:call)

        update_service.call

        expect(ChargeFilters::CreateOrUpdateBatchService).not_to have_received(:call)
      end
    end

    context "when charge has children that has been modified" do
      let(:child_charge) do
        create(
          :standard_charge,
          plan_id: child_plan.id,
          parent_id: charge_parent_id,
          billable_metric_id: billable_metric.id,
          properties: {amount: "500"}
        )
      end

      it "does not update charge properties" do
        update_service.call

        expect(child_charge.reload).to have_attributes(
          properties: {"amount" => "500"}
        )
      end
    end

    context "when charge has no children" do
      let(:child_charge) do
        create(
          :standard_charge,
          plan_id: child_plan.id,
          parent_id: nil,
          billable_metric_id: billable_metric.id,
          properties: {amount: "300"}
        )
      end

      before do
        allow(Charges::UpdateService).to receive(:call!).and_call_original
      end

      it "does not call the update service" do
        update_service.call

        expect(Charges::UpdateService).not_to have_received(:call!)
      end

      it "does not update charge properties" do
        update_service.call

        expect(child_charge.reload).to have_attributes(
          properties: {"amount" => "300"}
        )
      end
    end
  end
end
