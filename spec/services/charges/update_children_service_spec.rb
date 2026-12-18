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

  # Not let_it_be: the concurrent examples read these records from other database connections.
  let(:organization) { create_default(:organization) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:child_plan) { create(:plan, organization:, parent_id: plan.id) }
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

    context "when a child is updated concurrently", :premium, transaction: false do
      let(:cascade_args) { {charge:, params:, old_parent_attrs:, old_parent_applied_pricing_unit_attrs:} }
      let(:subscription) { create(:subscription, organization:, customer: create(:customer, organization:), plan: child_plan) }
      let(:plan_overrides) do
        {
          charges: [{
            id: child_charge.id,
            billable_metric_id: billable_metric.id,
            charge_model: "standard",
            invoice_display_name: child_charge.invoice_display_name,
            properties: {amount: "300"},
            applied_pricing_unit: {conversion_rate: 9.5}
          }]
        }
      end
      let(:resume) { Queue.new }
      let(:paused) { Queue.new }

      def in_thread(&block)
        Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }
      end

      def wait_for_blocked_session
        Timeout.timeout(10) { sleep(0.01) until lock_waits.positive? }
      end

      def override_child(params)
        Subscriptions::UpdateOrOverrideChargeService.call!(
          subscription: Subscription.find(subscription.id),
          charge: Charge.find(child_charge.id),
          params:
        )
      end

      def update_subscription(params)
        Subscriptions::UpdateService.call!(subscription: Subscription.find(subscription.id), params:)
      end

      context "when a cascade is in the middle of updating a child" do
        let(:next_cascade_args) do
          cascade_args.merge(
            params: params.merge(properties: {amount: "500"}, applied_pricing_unit: {conversion_rate: 3.0}),
            old_parent_attrs: old_parent_attrs.merge("properties" => {"amount" => "400"}),
            old_parent_applied_pricing_unit_attrs: old_parent_applied_pricing_unit_attrs.merge("conversion_rate" => 2.5),
            child_ids: [child_charge.id]
          )
        end
        let(:sibling_charge) do
          create(
            :standard_charge,
            plan: create(:plan, organization:, parent_id: plan.id),
            parent_id: charge.id,
            billable_metric:,
            properties: {amount: "300"}
          )
        end

        before do
          pause_token = Queue.new
          pause_token << true
          paused_queue = paused
          resume_queue = resume

          allow(Charges::UpdateService).to receive(:call!).and_wrap_original do |original, **kwargs|
            if pause_token.pop(timeout: 0)
              paused_queue << true
              resume_queue.pop(timeout: 10)
            end

            original.call(**kwargs)
          end
        end

        it "does not make another batch of the same cascade wait" do
          sibling_args = cascade_args.merge(child_ids: [sibling_charge.id])
          sibling_batch = in_thread { described_class.call(**sibling_args) }
          paused.pop(timeout: 10)

          expect(described_class.call(**cascade_args, child_ids: [child_charge.id])).to be_success
          expect(child_charge.reload.properties).to eq("amount" => "400")
          expect(sibling_charge.reload.properties).to eq("amount" => "300")

          resume << true

          expect(sibling_batch.value).to be_success
          expect(sibling_charge.reload.properties).to eq("amount" => "400")
        end

        it "applies the next cascade on top of it" do
          first_args = cascade_args.merge(child_ids: [child_charge.id])
          next_args = next_cascade_args
          first_cascade = in_thread { described_class.call(**first_args) }
          paused.pop(timeout: 10)
          next_cascade = in_thread { described_class.call(**next_args) }
          wait_for_blocked_session

          resume << true

          expect([first_cascade.value, next_cascade.value]).to all(be_success)
          expect(child_charge.reload.properties).to eq("amount" => "500")
          expect(child_charge.applied_pricing_unit.conversion_rate).to eq(3.0)
        end

        it "keeps a conversion rate set on the subscription meanwhile" do
          subscription
          first_args = cascade_args.merge(child_ids: [child_charge.id])
          cascade = in_thread { described_class.call(**first_args) }
          paused.pop(timeout: 10)
          override = in_thread { override_child({applied_pricing_unit: {conversion_rate: 9.5}}) }
          wait_for_blocked_session

          resume << true

          expect([cascade.value, override.value]).to all(be_success)
          expect(child_charge.reload.applied_pricing_unit.conversion_rate).to eq(9.5)
        end

        it "keeps the old price when it is set again on the subscription meanwhile" do
          subscription
          first_args = cascade_args.merge(child_ids: [child_charge.id])
          cascade = in_thread { described_class.call(**first_args) }
          paused.pop(timeout: 10)
          override = in_thread { override_child({properties: {amount: "300"}}) }
          wait_for_blocked_session

          resume << true

          expect([cascade.value, override.value]).to all(be_success)
          expect(child_charge.reload.properties).to eq("amount" => "300")
        end

        it "keeps a price and a conversion rate set with plan_overrides meanwhile" do
          subscription
          override_params = {plan_overrides:}
          first_args = cascade_args.merge(child_ids: [child_charge.id])
          cascade = in_thread { described_class.call(**first_args) }
          paused.pop(timeout: 10)
          override = in_thread { update_subscription(override_params) }
          wait_for_blocked_session

          resume << true

          expect([cascade.value, override.value]).to all(be_success)
          expect(child_charge.reload.properties).to eq("amount" => "300")
          expect(child_charge.applied_pricing_unit.conversion_rate).to eq(9.5)
        end
      end

      it "keeps a price set on the subscription but not committed yet" do
        subscription
        args = cascade_args.merge(child_ids: [child_charge.id])
        override = in_thread do
          Charge.transaction do
            override_child({properties: {amount: "777"}})
            paused << true
            resume.pop(timeout: 10)
          end
        end
        paused.pop(timeout: 10)
        cascade = in_thread { described_class.call(**args) }
        wait_for_blocked_session

        resume << true
        override.join

        expect(cascade.value).to be_success
        expect(child_charge.reload.properties).to eq("amount" => "777")
      end

      it "keeps a conversion rate set on the subscription but not committed yet" do
        subscription
        args = cascade_args.merge(child_ids: [child_charge.id])
        override = in_thread do
          Charge.transaction do
            override_child({applied_pricing_unit: {conversion_rate: 9.5}})
            paused << true
            resume.pop(timeout: 10)
          end
        end
        paused.pop(timeout: 10)
        cascade = in_thread { described_class.call(**args) }
        wait_for_blocked_session

        resume << true
        override.join

        expect(cascade.value).to be_success
        expect(child_charge.reload.properties).to eq("amount" => "400")
        expect(child_charge.applied_pricing_unit.conversion_rate).to eq(9.5)
      end

      it "does not create a charge again with plan_overrides when it is deleted meanwhile" do
        subscription
        override_params = {plan_overrides:}
        deletion = in_thread do
          Charge.transaction do
            Plan.no_touching { Charges::DestroyService.call!(charge: Charge.find(child_charge.id)) }
            paused << true
            resume.pop(timeout: 10)
          end
        end
        paused.pop(timeout: 10)
        override = in_thread { update_subscription(override_params) }
        wait_for_blocked_session

        resume << true
        deletion.join

        expect(override.value).to be_success
        expect(Charge.where(plan: child_plan)).to be_empty
      end
    end
  end
end
