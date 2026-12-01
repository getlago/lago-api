# frozen_string_literal: true

require "rails_helper"

RSpec.describe FixedCharges::DestroyService do
  subject(:destroy_service) { described_class.new(fixed_charge:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:membership, refind: true) { create(:membership) }
  let_it_be(:plan, refind: true) { create_default(:plan, organization:) }
  let_it_be(:add_on, refind: true) { create(:add_on, organization:) }
  let(:fixed_charge) { create(:fixed_charge, plan:, add_on:) }

  describe "#call" do
    it "soft deletes the fixed charge" do
      freeze_time do
        expect { destroy_service.call }.to change(FixedCharge, :count).by(-1)
          .and change { fixed_charge.reload.deleted_at }.from(nil).to(Time.current)
      end
    end

    it "returns the fixed charge in the result" do
      result = destroy_service.call

      expect(result).to be_success
      expect(result.fixed_charge).to eq(fixed_charge)
    end

    context "when fixed charge is not found" do
      let(:fixed_charge) { nil }

      it "returns an error" do
        result = destroy_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("fixed_charge_not_found")
      end
    end

    context "when fixed charge has associated records" do
      let(:tax) { create(:tax, organization:) }
      let(:applied_tax) { create(:fixed_charge_applied_tax, fixed_charge:, tax:) }
      let(:child_fixed_charge) { create(:fixed_charge, plan:, add_on:, parent: fixed_charge) }
      let(:fee) { create(:fee, fixed_charge:, organization:) }

      before do
        applied_tax
        child_fixed_charge
        fee
      end

      it "soft deletes the fixed charge and keeps associated records" do
        freeze_time do
          expect { destroy_service.call }.to change(FixedCharge, :count).by(-1)
            .and change { fixed_charge.reload.deleted_at }.from(nil).to(Time.current)
        end
      end

      it "does not delete associated applied taxes" do
        expect { destroy_service.call }.not_to change(FixedCharge::AppliedTax, :count)
      end

      it "does not delete child fixed charges" do
        expect { destroy_service.call }.not_to change { child_fixed_charge.reload.deleted_at }
      end

      it "does not delete associated fees" do
        expect { destroy_service.call }.not_to change { fee.reload.deleted_at }
      end
    end

    context "when fixed charge is already deleted" do
      let(:fixed_charge) { create(:fixed_charge, plan:, add_on:, deleted_at: 1.day.ago) }

      it "returns error" do
        result = destroy_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ServiceFailure)
        expect(result.error.code).to eq("fixed_charge_already_deleted")
      end
    end

    context "with cascade_updates" do
      subject(:destroy_service) { described_class.new(fixed_charge:, cascade_updates: true) }

      let_it_be(:child_plan, refind: true) { create(:plan, organization:, parent: plan) }
      let(:child_fixed_charge) { create(:fixed_charge, plan: child_plan, add_on:, parent: fixed_charge) }

      before do
        child_fixed_charge
      end

      it "enqueues FixedCharges::DestroyChildrenJob" do
        destroy_service.call

        expect(FixedCharges::DestroyChildrenJob).to have_been_enqueued.with(fixed_charge.id)
      end

      context "when fixed_charge has no children" do
        before { child_fixed_charge.update!(parent_id: nil) }

        it "does not enqueue FixedCharges::DestroyChildrenJob" do
          destroy_service.call

          expect(FixedCharges::DestroyChildrenJob).not_to have_been_enqueued
        end
      end
    end

    context "without cascade_updates when fixed_charge has children" do
      let(:child_plan) { create(:plan, organization:, parent: plan) }
      let(:child_fixed_charge) { create(:fixed_charge, plan: child_plan, add_on:, parent: fixed_charge) }

      before do
        child_fixed_charge
      end

      it "does not enqueue FixedCharges::DestroyChildrenJob" do
        destroy_service.call

        expect(FixedCharges::DestroyChildrenJob).not_to have_been_enqueued
      end
    end

    context "with notify_plan_update" do
      subject(:result) { described_class.call(fixed_charge:, notify_plan_update:) }

      let(:notify_plan_update) { true }
      let(:notified_plan) { fixed_charge.plan }
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        subscription = create(:subscription, organization:, customer:, plan: notified_plan)
        other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
        create(:invoice_subscription, organization:, invoice:, subscription:)
        create(:invoice_subscription, organization:, invoice: other_invoice, subscription: other_subscription)
      end

      it "sends the plan.updated webhook after commit, logs the activity and flags the plan's draft invoices" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(result).to be_success
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "when notify_plan_update is not given" do
        subject(:result) { described_class.call(fixed_charge:) }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the plan is a child plan" do
        let(:fixed_charge) { create(:fixed_charge, plan: create(:plan, organization:, parent: plan), add_on:) }

        it "sends the webhook and flags the draft invoices without an activity log" do
          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", notified_plan)

          expect(result).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(true)
        end
      end

      context "when the fixed charge is not found" do
        let(:fixed_charge) { nil }
        let(:notified_plan) { create(:plan, organization:) }

        it "notifies nothing and does not raise" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.error_code).to eq("fixed_charge_not_found")
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the write fails" do
        let(:fixed_charge) { create(:fixed_charge, plan:, add_on:, deleted_at: 1.day.ago) }

        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(true)
          allow(Utils::KafkaProducer).to receive(:produce_async)
        end

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result).to be_failure
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end
  end
end
