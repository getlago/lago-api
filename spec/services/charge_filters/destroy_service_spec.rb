# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChargeFilters::DestroyService do
  subject(:service) { described_class.call(charge_filter:) }

  let(:charge) { create(:standard_charge) }
  let(:charge_filter) { create(:charge_filter, charge:, code: "card_location_domestic_9f2a1c7b") }

  let(:card_location_filter) do
    create(
      :billable_metric_filter,
      billable_metric: charge.billable_metric,
      key: "card_location",
      values: %w[domestic international]
    )
  end

  describe "#call" do
    context "when charge_filter is nil" do
      subject(:service) { described_class.call(charge_filter: nil) }

      it "returns not found failure" do
        expect(service).not_to be_success
        expect(service.error).to be_a(BaseService::NotFoundFailure)
        expect(service.error.resource).to eq("charge_filter")
      end
    end

    context "with valid charge_filter" do
      let(:filter_value) do
        create(:charge_filter_value, charge_filter:, billable_metric_filter: card_location_filter, values: ["domestic"])
      end

      before { filter_value }

      it "soft deletes the charge filter" do
        expect { service }.to change { charge_filter.reload.discarded? }.from(false).to(true)
        expect(service).to be_success
        expect(service.charge_filter).to eq(charge_filter)
      end

      it "soft deletes the charge filter values" do
        expect { service }.to change { filter_value.reload.discarded? }.from(false).to(true)
        expect(filter_value.updated_at).to eq(filter_value.deleted_at)
      end

      it "returns the discarded charge filter" do
        result = service
        expect(result.charge_filter.deleted_at).to be_present
      end
    end

    context "with cascade_updates" do
      subject(:service) { described_class.call(charge_filter:, cascade_updates: true) }

      let(:child_plan) { create(:plan, organization: charge.organization, parent: charge.plan) }
      let(:child_charge) { create(:standard_charge, plan: child_plan, organization: charge.organization, billable_metric: charge.billable_metric, parent: charge) }
      let(:filter_value) { create(:charge_filter_value, charge_filter:, billable_metric_filter: card_location_filter, values: ["domestic"]) }

      before do
        filter_value
        create(:subscription, plan: child_plan, status: :active)
        child_charge
      end

      it "triggers filter-level cascade via ChargeFilters::CascadeJob" do
        service

        expect(ChargeFilters::CascadeJob).to have_been_enqueued.with(
          charge.id,
          "destroy",
          hash_including("card_location"),
          nil,
          nil,
          nil,
          "card_location_domestic_9f2a1c7b"
        )
      end
    end

    context "without cascade_updates when charge has children" do
      let(:child_plan) { create(:plan, organization: charge.organization, parent: charge.plan) }
      let(:child_charge) { create(:standard_charge, plan: child_plan, organization: charge.organization, billable_metric: charge.billable_metric, parent: charge) }
      let(:filter_value) { create(:charge_filter_value, charge_filter:, billable_metric_filter: card_location_filter, values: ["domestic"]) }

      before do
        filter_value
        create(:subscription, plan: child_plan, status: :active)
        child_charge
      end

      it "does not trigger cascade update" do
        service

        expect(ChargeFilters::CascadeJob).not_to have_been_enqueued
      end
    end

    context "with notify_plan_update" do
      subject(:service) { described_class.call(charge_filter:, notify_plan_update:) }

      let(:notify_plan_update) { true }
      let(:organization) { charge.plan.organization }
      let(:notified_plan) { charge.plan }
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
        expect { service }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", charge.plan)

        expect(service).to be_success
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(charge.plan)
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "when notify_plan_update is not given" do
        subject(:service) { described_class.call(charge_filter:) }

        it "notifies nothing" do
          expect { service }.not_to have_enqueued_job(SendWebhookJob)

          expect(service).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the plan is a child plan" do
        let(:parent_charge) { create(:standard_charge) }
        let(:charge) do
          create(
            :standard_charge,
            plan: create(:plan, organization: parent_charge.organization, parent: parent_charge.plan),
            organization: parent_charge.organization,
            billable_metric: parent_charge.billable_metric,
            parent: parent_charge
          )
        end

        it "sends the webhook and flags the draft invoices without an activity log" do
          expect { service }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", charge.plan)

          expect(service).to be_success
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(true)
        end
      end

      context "when the charge_filter is not found" do
        let(:organization) { create(:organization) }
        let(:notified_plan) { create(:plan, organization:) }
        let(:charge_filter) { nil }

        it "notifies nothing and does not raise" do
          expect { service }.not_to have_enqueued_job(SendWebhookJob)

          expect(service.error.error_code).to eq("charge_filter_not_found")
          expect(Utils::ActivityLog).not_to have_received(:produce)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end

      context "when the write fails" do
        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(true)
          allow(Utils::KafkaProducer).to receive(:produce_async)
          allow(charge_filter).to receive(:discard!).and_raise(ActiveRecord::RecordInvalid.new(charge_filter))
        end

        it "notifies nothing" do
          expect { service }.not_to have_enqueued_job(SendWebhookJob)

          expect(service).to be_failure
          expect(Utils::KafkaProducer).not_to have_received(:produce_async)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end
  end
end
