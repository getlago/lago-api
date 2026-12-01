# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V1::Plans::Charges::FiltersController do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:plan, refind: true) { create_default(:plan, organization:) }
  let_it_be(:billable_metric, refind: true) { create_default(:billable_metric, organization:) }
  let(:charge) { create(:standard_charge, plan:, organization:, billable_metric:) }
  let(:billable_metric_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[us eu]) }

  describe "GET /api/v1/plans/:plan_code/charges/:charge_code/filters" do
    subject { get_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters") }

    let(:charge_filter) { create(:charge_filter, charge:) }

    before do
      create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["us"])
    end

    it "returns a list of charge filters" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:filters]).to be_present
      expect(json[:filters].length).to eq(1)
      expect(json[:filters].first[:lago_id]).to eq(charge_filter.id)
    end

    it "returns pagination metadata" do
      subject

      expect(json[:meta]).to include(
        current_page: 1,
        next_page: nil,
        prev_page: nil,
        total_pages: 1,
        total_count: 1
      )
    end

    context "when plan does not exist" do
      subject { get_with_token(organization, "/api/v1/plans/invalid_code/charges/#{charge.code}/filters") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("plan")
      end
    end

    context "when charge does not exist" do
      subject { get_with_token(organization, "/api/v1/plans/#{plan.code}/charges/invalid_code/filters") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge")
      end
    end
  end

  describe "GET /api/v1/plans/:plan_code/charges/:charge_code/filters/:id" do
    subject { get_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{charge_filter.id}") }

    let(:charge_filter) { create(:charge_filter, charge:, invoice_display_name: "US Region") }

    before do
      create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["us"])
    end

    it "returns the charge filter" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:filter][:lago_id]).to eq(charge_filter.id)
      expect(json[:filter][:invoice_display_name]).to eq("US Region")
      expect(json[:filter][:values]).to eq({region: ["us"]})
    end

    context "when plan does not exist" do
      subject { get_with_token(organization, "/api/v1/plans/invalid_code/charges/#{charge.code}/filters/#{charge_filter.id}") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("plan")
      end
    end

    context "when charge does not exist" do
      subject { get_with_token(organization, "/api/v1/plans/#{plan.code}/charges/invalid_code/filters/#{charge_filter.id}") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge")
      end
    end

    context "when charge filter does not exist" do
      subject { get_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{SecureRandom.uuid}") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge_filter")
      end
    end
  end

  describe "POST /api/v1/plans/:plan_code/charges/:charge_code/filters" do
    subject { post_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters", {filter: create_params}) }

    let(:create_params) do
      {
        invoice_display_name: "US Region Filter",
        properties: {amount: "50"},
        values: {billable_metric_filter.key => ["us"]}
      }
    end

    it "creates a new charge filter" do
      expect { subject }.to change { charge.filters.count }.by(1)

      expect(response).to have_http_status(:success)
      expect(json[:filter][:invoice_display_name]).to eq("US Region Filter")
      expect(json[:filter][:properties]).to include(amount: "50")
      expect(json[:filter][:values]).to eq({region: ["us"]})
    end

    context "when plan does not exist" do
      subject { post_with_token(organization, "/api/v1/plans/invalid_code/charges/#{charge.code}/filters", {filter: create_params}) }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("plan")
      end
    end

    context "when charge does not exist" do
      subject { post_with_token(organization, "/api/v1/plans/#{plan.code}/charges/invalid_code/filters", {filter: create_params}) }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge")
      end
    end

    context "when values are missing" do
      let(:create_params) do
        {
          invoice_display_name: "US Region Filter",
          properties: {amount: "50"}
        }
      end

      it "returns validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:error_details]).to include(:values)
      end
    end

    context "with cascade_updates" do
      subject do
        post_with_token(
          organization,
          "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters",
          {filter: create_params.merge(cascade_updates: true)}
        )
      end

      let(:child_plan) { create(:plan, organization:, parent: plan) }
      let(:child_charge) { create(:standard_charge, plan: child_plan, organization:, billable_metric:, parent: charge) }

      before do
        create(:subscription, plan: child_plan, status: :active)
        child_charge
      end

      it "triggers cascade to children" do
        subject

        expect(response).to have_http_status(:success)
        expect(ChargeFilters::CascadeJob).to have_been_enqueued
      end
    end

    context "with presentation_group_keys" do
      let(:create_params) do
        {
          invoice_display_name: "US Region Filter",
          properties: {amount: "50", presentation_group_keys: [{value: "region"}]},
          values: {billable_metric_filter.key => ["us"]}
        }
      end

      it "ignores presentation_group_keys" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:filter][:properties]).not_to have_key(:presentation_group_keys)
      end
    end

    context "with a draft invoice of a subscription on the plan" do
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        subscription = create(:subscription, organization:, customer:, plan:)
        other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
        create(:invoice_subscription, organization:, invoice:, subscription:)
        create(:invoice_subscription, organization:, invoice: other_invoice, subscription: other_subscription)
      end

      it "notifies the plan update like a plan-level write" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(response).to have_http_status(:success)
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "when values are missing" do
        let(:create_params) { {invoice_display_name: "US Region Filter", properties: {amount: "50"}} }

        it "notifies nothing" do
          expect { subject }.not_to have_enqueued_job(SendWebhookJob)

          expect(response).to have_http_status(:unprocessable_content)
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end
  end

  describe "PUT /api/v1/plans/:plan_code/charges/:charge_code/filters/:id" do
    subject { put_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{charge_filter.id}", {filter: update_params}) }

    let(:charge_filter) { create(:charge_filter, charge:, invoice_display_name: "Original Name", properties: {"amount" => "10"}) }
    let(:update_params) do
      {
        invoice_display_name: "Updated Name",
        properties: {amount: "100"}
      }
    end

    before do
      create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["us"])
    end

    it "updates the charge filter" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:filter][:invoice_display_name]).to eq("Updated Name")
      expect(json[:filter][:properties]).to include(amount: "100")
    end

    context "when plan does not exist" do
      subject { put_with_token(organization, "/api/v1/plans/invalid_code/charges/#{charge.code}/filters/#{charge_filter.id}", {filter: update_params}) }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("plan")
      end
    end

    context "when charge does not exist" do
      subject { put_with_token(organization, "/api/v1/plans/#{plan.code}/charges/invalid_code/filters/#{charge_filter.id}", {filter: update_params}) }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge")
      end
    end

    context "when charge filter does not exist" do
      subject { put_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{SecureRandom.uuid}", {filter: update_params}) }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge_filter")
      end
    end

    context "with presentation_group_keys" do
      let(:update_params) do
        {
          properties: {amount: "100", presentation_group_keys: [{value: "region"}]}
        }
      end

      it "ignores presentation_group_keys" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:filter][:properties]).not_to have_key(:presentation_group_keys)
      end
    end

    context "with a draft invoice of a subscription on the plan" do
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        subscription = create(:subscription, organization:, customer:, plan:)
        other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
        create(:invoice_subscription, organization:, invoice:, subscription:)
        create(:invoice_subscription, organization:, invoice: other_invoice, subscription: other_subscription)
      end

      it "notifies the plan update like a plan-level write" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(response).to have_http_status(:success)
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "when the charge filter does not exist" do
        subject do
          put_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{SecureRandom.uuid}", {filter: update_params})
        end

        it "notifies nothing" do
          expect { subject }.not_to have_enqueued_job(SendWebhookJob)

          expect(response).to be_not_found_error("charge_filter")
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end
  end

  describe "DELETE /api/v1/plans/:plan_code/charges/:charge_code/filters/:id" do
    subject { delete_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{charge_filter.id}") }

    let(:charge_filter) { create(:charge_filter, charge:) }
    let(:charge_filter_value) do
      create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["us"])
    end

    before { charge_filter_value }

    it "soft deletes the charge filter" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:filter][:lago_id]).to eq(charge_filter.id)
      expect(charge_filter.reload.deleted_at).to be_present
    end

    it "soft deletes the charge filter values" do
      subject

      expect(charge_filter_value.reload.deleted_at).to be_present
    end

    context "when plan does not exist" do
      subject { delete_with_token(organization, "/api/v1/plans/invalid_code/charges/#{charge.code}/filters/#{charge_filter.id}") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("plan")
      end
    end

    context "when charge does not exist" do
      subject { delete_with_token(organization, "/api/v1/plans/#{plan.code}/charges/invalid_code/filters/#{charge_filter.id}") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge")
      end
    end

    context "when charge filter does not exist" do
      subject { delete_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{SecureRandom.uuid}") }

      it "returns not found error" do
        subject

        expect(response).to be_not_found_error("charge_filter")
      end
    end

    context "with a draft invoice of a subscription on the plan" do
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, :draft, organization:, customer:) }
      let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        subscription = create(:subscription, organization:, customer:, plan:)
        other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
        create(:invoice_subscription, organization:, invoice:, subscription:)
        create(:invoice_subscription, organization:, invoice: other_invoice, subscription: other_subscription)
      end

      it "notifies the plan update like a plan-level write" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

        expect(response).to have_http_status(:success)
        expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
        expect(invoice.reload.ready_to_be_refreshed).to be(true)
        expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
      end

      context "when the charge filter does not exist" do
        subject { delete_with_token(organization, "/api/v1/plans/#{plan.code}/charges/#{charge.code}/filters/#{SecureRandom.uuid}") }

        it "notifies nothing" do
          expect { subject }.not_to have_enqueued_job(SendWebhookJob)

          expect(response).to be_not_found_error("charge_filter")
          expect(invoice.reload.ready_to_be_refreshed).to be(false)
        end
      end
    end
  end
end
