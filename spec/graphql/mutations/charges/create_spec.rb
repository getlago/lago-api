# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Charges::Create, type: :graphql do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "charges:create" }
  let(:organization) { membership.organization }
  let(:mutation) do
    <<~GQL
      mutation($input: ChargeCreateInput!) {
        createCharge(input: $input) {
          id
          code
          invoiceDisplayName
          chargeModel
          payInAdvance
          prorated
          invoiceable
          minAmountCents
          properties {
            amount
          }
          billableMetric {
            id
          }
        }
      }
    GQL
  end

  let_it_be(:membership) { create_default(:membership) }
  let_it_be(:plan) { create_default(:plan, organization:) }
  let_it_be(:billable_metric) { create_default(:billable_metric, organization:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "charges:create"

  it "creates a charge" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          planId: plan.id,
          billableMetricId: billable_metric.id,
          chargeModel: "standard",
          code: "my_charge",
          invoiceDisplayName: "My Charge",
          payInAdvance: false,
          prorated: false,
          properties: {
            amount: "10"
          }
        }
      }
    )

    result_data = result["data"]["createCharge"]

    expect(result_data["id"]).to be_present
    expect(result_data["code"]).to eq("my_charge")
    expect(result_data["invoiceDisplayName"]).to eq("My Charge")
    expect(result_data["chargeModel"]).to eq("standard")
    expect(result_data["payInAdvance"]).to eq(false)
    expect(result_data["prorated"]).to eq(false)
    expect(result_data["properties"]["amount"]).to eq("10")
    expect(result_data["billableMetric"]["id"]).to eq(billable_metric.id)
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
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {planId: plan.id, billableMetricId: billable_metric.id, chargeModel: "standard", code: "notified", properties: {amount: "10"}}}
      )

      expect(result["data"]["createCharge"]["code"]).to eq("notified")
      expect(SendWebhookJob).to have_been_enqueued.with("plan.updated", plan)
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
      expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
    end

    context "when the write fails" do
      before { create(:standard_charge, organization:, plan_id: plan.id, billable_metric:, code: "taken") }

      it "does not notify the plan update" do
        result = execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query: mutation,
          variables: {input: {planId: plan.id, billableMetricId: billable_metric.id, chargeModel: "standard", code: "taken", properties: {amount: "10"}}}
        )

        expect(result["errors"]).to be_present
        expect(SendWebhookJob).not_to have_been_enqueued.with("plan.updated", plan)
        expect(invoice.reload.ready_to_be_refreshed).to be(false)
      end
    end
  end

  context "with filters" do
    let(:billable_metric_filter) { create(:billable_metric_filter, billable_metric:, values: %w[value1 value2]) }

    it "creates a charge with filters" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            planId: plan.id,
            billableMetricId: billable_metric.id,
            chargeModel: "standard",
            code: "charge_with_filters",
            properties: {
              amount: "10"
            },
            filters: [
              {
                invoiceDisplayName: "Filter 1",
                properties: {amount: "20"},
                values: {billable_metric_filter.key.to_s => ["value1"]}
              }
            ]
          }
        }
      )

      result_data = result["data"]["createCharge"]
      expect(result_data["id"]).to be_present
    end
  end

  context "when plan does not exist" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            planId: "unknown",
            billableMetricId: billable_metric.id,
            chargeModel: "standard",
            properties: {amount: "10"}
          }
        }
      )

      expect_not_found(result)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end
end
