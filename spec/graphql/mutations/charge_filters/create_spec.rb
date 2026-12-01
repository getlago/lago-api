# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ChargeFilters::Create, type: :graphql do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "charges:create" }
  let(:organization) { membership.organization }
  let(:billable_metric_filter) { create(:billable_metric_filter, billable_metric:, values: %w[value1 value2 value3]) }
  let(:charge) { create(:standard_charge, plan:, billable_metric:) }
  let(:mutation) do
    <<~GQL
      mutation($input: ChargeFilterCreateInput!) {
        createChargeFilter(input: $input) {
          id
          chargeCode
          invoiceDisplayName
          properties {
            amount
          }
          values
        }
      }
    GQL
  end

  let_it_be(:membership, refind: true) { create_default(:membership) }
  let_it_be(:plan, refind: true) { create_default(:plan, organization:) }
  let_it_be(:billable_metric) { create_default(:billable_metric, organization:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "charges:create"

  it "creates a charge filter" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          chargeId: charge.id,
          invoiceDisplayName: "My Filter",
          properties: {
            amount: "50"
          },
          values: {
            billable_metric_filter.key.to_s => ["value1", "value2"]
          }
        }
      }
    )

    result_data = result["data"]["createChargeFilter"]

    expect(result_data["id"]).to be_present
    expect(result_data["chargeCode"]).to eq(charge.code)
    expect(result_data["invoiceDisplayName"]).to eq("My Filter")
    expect(result_data["properties"]["amount"]).to eq("50")
    expect(result_data["values"][billable_metric_filter.key]).to eq(["value1", "value2"])
  end

  context "when charge does not exist" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            chargeId: "unknown",
            properties: {amount: "50"},
            values: {"key" => ["value"]}
          }
        }
      )

      expect_not_found(result)
    end
  end

  context "when values are not provided" do
    it "returns a validation error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            chargeId: charge.id,
            properties: {amount: "50"},
            values: {}
          }
        }
      )

      expect_unprocessable_entity(result)
    end
  end

  context "with a draft invoice of a subscription on the plan" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables:
      )
    end

    let(:variables) { {input: {chargeId: charge.id, properties: {amount: "50"}, values: {billable_metric_filter.key.to_s => ["value1"]}}} }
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
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

      expect(result["data"]["createChargeFilter"]["id"]).to be_present
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
      expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
    end

    context "when the write fails" do
      let(:variables) { {input: {chargeId: charge.id, properties: {amount: "50"}, values: {}}} }

      it "notifies nothing" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect_unprocessable_entity(result)
        expect(invoice.reload.ready_to_be_refreshed).to be(false)
      end
    end
  end
end
