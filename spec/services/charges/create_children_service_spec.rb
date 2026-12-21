# frozen_string_literal: true

require "rails_helper"

RSpec.describe Charges::CreateChildrenService do
  subject(:create_service) { described_class.new(child_ids:, charge:, payload:) }

  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:plan, refind: true) { create(:plan, organization:) }
  let_it_be(:billable_metric, refind: true) { create(:billable_metric, organization:) }
  let(:charge) { create(:standard_charge, organization:, plan:, billable_metric:) }
  let(:child_ids) { child_plan.id }
  let(:payload) { {} }
  let(:billable_metric_filters) { create_list(:billable_metric_filter, 2, billable_metric:) }
  let(:billable_metric_filter) { billable_metric_filters.first }

  let_it_be(:parent_id, refind: true) { plan.id }
  let_it_be(:child_plan, refind: true) { create(:plan, organization:, parent_id:) }

  before do
    charge
    child_plan
  end

  describe "#call" do
    context "when charge is not found" do
      let(:charge) { nil }

      it "returns an error" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("charge_not_found")
      end
    end

    context "when child charge is successfully added" do
      let(:payload) do
        {
          billable_metric_id: billable_metric.id,
          charge_model: "standard",
          pay_in_advance: false,
          prorated: false,
          invoiceable: false,
          min_amount_cents: 10,
          filters: [
            {
              invoice_display_name: "Card filter",
              properties: {amount: "90"},
              values: {billable_metric_filter.key => [billable_metric_filter.values.first]}
            }
          ]
        }
      end

      it "creates new charge" do
        expect { create_service.call }.to change(Charge, :count).by(1)
      end

      # The API creates the parent charge with notify_plan_update: true, then the job cascades it to the children.
      it "notifies the parent plan once and never the child plan" do
        parent_charge = Charges::CreateService.call!(plan:, params: payload.merge(code: "api_charge"), notify_plan_update: true).charge
        described_class.call!(child_ids: child_plan.id, charge: parent_charge, payload:)

        expect(child_plan.charges.sole.parent_id).to eq(parent_charge.id)
        expect(SendWebhookJob).to have_been_enqueued.with("plan.updated", plan).exactly(:once)
        expect(SendWebhookJob).not_to have_been_enqueued.with("plan.updated", child_plan)
        expect(Utils::ActivityLog).to have_received(:produce).with(plan, "plan.updated", any_args).once
        expect(Utils::ActivityLog).not_to have_received(:produce).with(child_plan, "plan.updated", any_args)
      end

      it "does not touch plan" do
        freeze_time do
          expect { create_service.call }.not_to change { child_plan.reload.updated_at }
        end
      end

      it "sets correctly attributes" do
        create_service.call

        stored_charge = child_plan.reload.charges.first

        expect(stored_charge).to have_attributes(
          organization_id: organization.id,
          prorated: false,
          pay_in_advance: false,
          parent_id: charge.id,
          properties: {"amount" => "0"}
        )

        expect(stored_charge.filters.first).to have_attributes(
          invoice_display_name: "Card filter",
          properties: {"amount" => "90"}
        )

        expect(stored_charge.filters.first.values.first).to have_attributes(
          billable_metric_filter_id: billable_metric_filter.id,
          values: [billable_metric_filter.values.first]
        )
      end
    end

    context "when the child plan already has a charge for this parent" do
      let(:payload) { {billable_metric_id: billable_metric.id, charge_model: "standard"} }

      before do
        create(:standard_charge, organization:, plan: child_plan, billable_metric:, parent_id: charge.id)
      end

      it "does not create a second copy" do
        result = nil

        expect { result = create_service.call }.not_to change(Charge, :count)
        expect(result).to be_success
      end

      it "creates the charge again when the existing copy is discarded" do
        child_plan.charges.find_by(parent_id: charge.id).discard!

        expect { create_service.call }.to change(Charge, :count).by(1)
      end
    end
  end
end
