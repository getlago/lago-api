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

    let(:variables) { {input: {id: charge_filter.id, invoiceDisplayName: "Updated Filter"}} }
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

      expect(result["data"]["updateChargeFilter"]["id"]).to be_present
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
      expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
    end

    context "when the write fails" do
      let(:variables) { {input: {id: "unknown", invoiceDisplayName: "Updated Filter"}} }

      it "notifies nothing" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect_not_found(result)
        expect(invoice.reload.ready_to_be_refreshed).to be(false)
      end
    end
  end
end
