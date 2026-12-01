# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChargeFilters::UpdateService do
  subject(:service) { described_class.call(charge_filter:, params:) }

  let(:charge) { create(:standard_charge) }
  let(:charge_filter) do
    create(:charge_filter, charge:, invoice_display_name: "Original Name", properties: {"amount" => "10"}, code: "card_location_domestic_9f2a1c7b")
  end
  let(:params) { {} }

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
      subject(:service) { described_class.call(charge_filter: nil, params: {}) }

      it "returns not found failure" do
        expect(service).not_to be_success
        expect(service.error).to be_a(BaseService::NotFoundFailure)
        expect(service.error.resource).to eq("charge_filter")
      end
    end

    context "when updating invoice_display_name and properties" do
      let(:params) do
        {
          invoice_display_name: "New Display Name",
          properties: {amount: "200"}
        }
      end

      before do
        create(:charge_filter_value, charge_filter:, billable_metric_filter: card_location_filter, values: ["domestic"])
      end

      it "updates both attributes" do
        expect(service).to be_success
        expect(charge_filter.reload).to have_attributes(
          invoice_display_name: "New Display Name",
          properties: {"amount" => "200"}
        )
      end
    end

    context "with presentation_group_keys in properties" do
      let(:params) do
        {
          properties: {amount: "200", presentation_group_keys: [{value: "region"}]}
        }
      end

      it "ignores presentation_group_keys" do
        expect(service).to be_success
        expect(charge_filter.reload.properties).to eq({"amount" => "200"})
        expect(charge_filter.reload.properties).not_to have_key("presentation_group_keys")
      end
    end

    context "with graduated charge model" do
      let(:charge) { create(:graduated_charge) }
      let(:charge_filter) { create(:charge_filter, charge:, properties: {"graduated_ranges" => [{"from_value" => 0, "to_value" => nil, "per_unit_amount" => "0", "flat_amount" => "100"}]}) }
      let(:params) do
        {
          properties: {
            amount: "10",
            graduated_ranges: [{from_value: 0, to_value: nil, per_unit_amount: "0", flat_amount: "200"}]
          }
        }
      end

      it "filters properties based on charge model" do
        expect(service).to be_success
        expect(charge_filter.reload.properties).to eq(
          "graduated_ranges" => [
            {"from_value" => 0, "to_value" => nil, "per_unit_amount" => "0", "flat_amount" => "200"}
          ]
        )
      end
    end

    context "with cascade_updates" do
      subject(:service) { described_class.call(charge_filter:, params:, cascade_updates: true) }

      let(:child_plan) { create(:plan, organization: charge.organization, parent: charge.plan) }
      let(:child_charge) { create(:standard_charge, plan: child_plan, organization: charge.organization, billable_metric: charge.billable_metric, parent: charge) }
      let(:params) { {properties: {amount: "150"}} }

      before do
        create(:charge_filter_value, charge_filter:, billable_metric_filter: card_location_filter, values: ["domestic"])
        create(:subscription, plan: child_plan, status: :active)
        child_charge
      end

      it "triggers filter-level cascade via ChargeFilters::CascadeJob" do
        service

        expect(ChargeFilters::CascadeJob).to have_been_enqueued.with(
          charge.id,
          "update",
          hash_including("card_location"),
          hash_including("amount"),
          hash_including("amount"),
          anything,
          "card_location_domestic_9f2a1c7b"
        )
      end
    end

    context "without cascade_updates when charge has children" do
      let(:child_plan) { create(:plan, organization: charge.organization, parent: charge.plan) }
      let(:child_charge) { create(:standard_charge, plan: child_plan, organization: charge.organization, billable_metric: charge.billable_metric, parent: charge) }
      let(:params) { {properties: {amount: "150"}} }

      before do
        create(:charge_filter_value, charge_filter:, billable_metric_filter: card_location_filter, values: ["domestic"])
        create(:subscription, plan: child_plan, status: :active)
        child_charge
      end

      it "does not trigger cascade update" do
        service

        expect(ChargeFilters::CascadeJob).not_to have_been_enqueued
      end
    end

    context "with notify_plan_update" do
      subject(:service) { described_class.call(charge_filter:, params:, notify_plan_update:) }

      let(:notify_plan_update) { true }
      let(:organization) { charge.plan.organization }
      let(:notified_plan) { charge.plan }
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:params) { {invoice_display_name: "New Display Name"} }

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
        subject(:service) { described_class.call(charge_filter:, params:) }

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
        let(:params) { {invoice_display_name: "New Display Name"} }

        before do
          allow(Utils::ActivityLog).to receive(:available?).and_return(true)
          allow(Utils::KafkaProducer).to receive(:produce_async)
          allow(charge_filter).to receive(:save!).and_raise(ActiveRecord::RecordInvalid.new(charge_filter))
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
