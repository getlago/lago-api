# frozen_string_literal: true

require "rails_helper"

RSpec.describe Charges::DestroyService do
  subject(:destroy_service) { described_class.new(charge:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:membership, refind: true) { create(:membership) }
  let_it_be(:billable_metric, refind: true) { create(:billable_metric, organization:) }

  before_all do
    create_default(:customer)
    create_default(:plan)
  end

  let_it_be(:subscription, refind: true) { create(:subscription) }
  let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:) }

  let(:filters) { create_list(:billable_metric_filter, 2, billable_metric:) }
  let(:charge_filter) { create(:charge_filter, charge:) }
  let(:filter_value) do
    create(:charge_filter_value, charge_filter:, billable_metric_filter: filters.first)
  end

  before do
    charge
    filter_value
  end

  describe "#call" do
    it "soft deletes the charge" do
      freeze_time do
        expect { destroy_service.call }.to change(Charge, :count).by(-1)
          .and change { charge.reload.deleted_at }.from(nil).to(Time.current)
      end
    end

    it "soft deletes all related filters" do
      freeze_time do
        expect { destroy_service.call }.to change { charge_filter.reload.deleted_at }.from(nil).to(Time.current)
          .and change(charge_filter, :updated_at).to(Time.current)
      end
    end

    it "soft deletes all related filter values" do
      freeze_time do
        expect { destroy_service.call }.to change { filter_value.reload.deleted_at }.from(nil).to(Time.current)
          .and change(filter_value, :updated_at).to(Time.current)
      end
    end

    context "when charge is not found" do
      it "returns an error" do
        result = described_class.call(charge: nil)

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("charge_not_found")
      end
    end

    context "with notify_plan_update" do
      subject(:result) { described_class.call(charge:, notify_plan_update: true) }

      let(:plan) { subscription.plan }
      let(:invoice) { create(:invoice, :draft) }
      let(:other_invoice) { create(:invoice, :draft) }

      before do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        allow(Utils::KafkaProducer).to receive(:produce_async)

        create(:invoice_subscription, invoice:, subscription:)
        create(:invoice_subscription, invoice: other_invoice, subscription: create(:subscription, plan: create(:plan)))
      end

      it "sends the plan.updated webhook, produces the activity log and flags the plan's draft invoices" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(result.charge).to be_discarded
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(Utils::KafkaProducer).to have_received(:produce_async).once
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "when notify_plan_update is not given" do
        subject(:result) { described_class.call(charge:) }

        it "notifies nothing" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.charge).to be_discarded
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the plan is a child plan" do
        let(:plan) { create(:plan, parent: subscription.plan) }
        let(:charge) { create(:standard_charge, plan:, billable_metric:) }

        before do
          create(:invoice_subscription, invoice:, subscription: create(:subscription, plan:))
        end

        it "sends the webhook and flags the draft invoices without an activity log" do
          expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

          expect(result.charge).to be_discarded
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(true)
        end
      end

      context "when the charge is not found" do
        subject(:result) { described_class.call(charge: nil, notify_plan_update: true) }

        it "notifies nothing and does not raise" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)

          expect(result.error.error_code).to eq("charge_not_found")
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end

    context "with cascade_updates" do
      subject(:destroy_service) { described_class.new(charge:, cascade_updates: true) }

      let_it_be(:child_plan, refind: true) { create(:plan, organization:, parent: subscription.plan) }
      let(:child_charge) { create(:standard_charge, plan: child_plan, billable_metric:, parent: charge) }

      before do
        child_charge
      end

      it "enqueues Charges::DestroyChildrenJob" do
        destroy_service.call

        expect(Charges::DestroyChildrenJob).to have_been_enqueued.with(charge.id)
      end

      context "when charge has no children" do
        before { child_charge.update!(parent_id: nil) }

        it "does not enqueue Charges::DestroyChildrenJob" do
          destroy_service.call

          expect(Charges::DestroyChildrenJob).not_to have_been_enqueued
        end
      end
    end

    context "without cascade_updates when charge has children" do
      let(:child_plan) { create(:plan, organization:, parent: subscription.plan) }
      let(:child_charge) { create(:standard_charge, plan: child_plan, billable_metric:, parent: charge) }

      before do
        child_charge
      end

      it "does not enqueue Charges::DestroyChildrenJob" do
        destroy_service.call

        expect(Charges::DestroyChildrenJob).not_to have_been_enqueued
      end
    end
  end
end
