# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ChargeFilters::Update, type: :graphql do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "charges:update" }
  let(:organization) { membership.organization }
  let(:charge) { create(:standard_charge, plan:, billable_metric:) }
  let(:charge_filter) { create(:charge_filter, charge:) }
  let(:mutation) do
    <<~GQL
      mutation($input: ChargeFilterUpdateInput!) {
        updateChargeFilter(input: $input) {
          id
          invoiceDisplayName
          properties {
            amount
          }
        }
      }
    GQL
  end

  let_it_be(:membership, refind: true) { create_default(:membership) }
  let_it_be(:plan, refind: true) { create_default(:plan, organization:) }
  let_it_be(:billable_metric) { create_default(:billable_metric, organization:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "charges:update"

  it "updates a charge filter" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          id: charge_filter.id,
          invoiceDisplayName: "Updated Filter",
          properties: {
            amount: "75"
          }
        }
      }
    )

    result_data = result["data"]["updateChargeFilter"]

    expect(result_data["id"]).to eq(charge_filter.id)
    expect(result_data["invoiceDisplayName"]).to eq("Updated Filter")
    expect(result_data["properties"]["amount"]).to eq("75")
  end

  context "with cascade_updates" do
    it "updates a charge filter with cascade" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: charge_filter.id,
            invoiceDisplayName: "Updated Filter with Cascade",
            cascadeUpdates: true
          }
        }
      )

      result_data = result["data"]["updateChargeFilter"]

      expect(result_data["id"]).to eq(charge_filter.id)
      expect(result_data["invoiceDisplayName"]).to eq("Updated Filter with Cascade")
    end
  end

  context "when charge filter does not exist" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: "unknown",
            invoiceDisplayName: "Updated"
          }
        }
      )

      expect_not_found(result)
    end
  end

  context "with a charge-level write" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables:
      )
    end

    let(:variables) { {input: {id: charge_filter.id, invoiceDisplayName: "Updated Filter"}} }

    it "notifies the plan update like a plan-level write" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

      expect(result["data"]["updateChargeFilter"]["id"]).to be_present
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      expect(Plans::FlagDraftInvoicesForRefreshJob).to have_been_enqueued.with(plan.id)
    end

    context "when the filter belongs to a child plan" do
      let(:child_plan) { create(:plan, organization:, parent: plan) }
      let(:charge) { create(:standard_charge, plan: child_plan, billable_metric:) }

      it "notifies nothing" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect(result["data"]["updateChargeFilter"]["id"]).to be_present
        expect(Plans::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
      end
    end

    context "when the write fails" do
      let(:variables) { {input: {id: "unknown", invoiceDisplayName: "Updated Filter"}} }

      it "notifies nothing" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect_not_found(result)
        expect(Plans::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
      end
    end
  end
end
