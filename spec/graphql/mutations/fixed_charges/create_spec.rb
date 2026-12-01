# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::FixedCharges::Create, type: :graphql do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "charges:create" }
  let(:organization) { membership.organization }
  let(:plan) { create(:plan, organization:) }
  let(:mutation) do
    <<~GQL
      mutation($input: FixedChargeCreateInput!) {
        createFixedCharge(input: $input) {
          id
          code
          invoiceDisplayName
          chargeModel
          payInAdvance
          prorated
          units
          properties {
            amount
          }
          addOn {
            id
          }
        }
      }
    GQL
  end

  let_it_be(:membership) { create_default(:membership) }
  let_it_be(:add_on) { create_default(:add_on, organization:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "charges:create"

  it "creates a fixed charge" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          planId: plan.id,
          addOnId: add_on.id,
          chargeModel: "standard",
          code: "my_fixed_charge",
          invoiceDisplayName: "My Fixed Charge",
          payInAdvance: false,
          prorated: false,
          units: "10",
          properties: {
            amount: "100"
          }
        }
      }
    )

    result_data = result["data"]["createFixedCharge"]

    expect(result_data["id"]).to be_present
    expect(result_data["code"]).to eq("my_fixed_charge")
    expect(result_data["invoiceDisplayName"]).to eq("My Fixed Charge")
    expect(result_data["chargeModel"]).to eq("standard")
    expect(result_data["payInAdvance"]).to eq(false)
    expect(result_data["prorated"]).to eq(false)
    expect(result_data["units"]).to eq("10")
    expect(result_data["properties"]["amount"]).to eq("100")
    expect(result_data["addOn"]["id"]).to eq(add_on.id)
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
            addOnId: add_on.id,
            chargeModel: "standard",
            properties: {amount: "100"}
          }
        }
      )

      expect_not_found(result)
    end
  end

  context "when add_on_id is blank" do
    before { plan }

    it "returns a validation error and does not create a fixed charge" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            planId: plan.id,
            addOnId: "",
            chargeModel: "standard",
            properties: {amount: "100"}
          }
        }
      )

      expect_unprocessable_entity(result, details: {addOnId: ["value_is_mandatory"]})
      expect(FixedCharge.count).to eq(0)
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

    let(:variables) { {input: {planId: plan.id, addOnId: add_on.id, chargeModel: "standard", code: "notified_fixed_charge", units: "10", properties: {amount: "100"}}} }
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

      expect(result["data"]["createFixedCharge"]["id"]).to be_present
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
      expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
    end

    context "when the write fails" do
      let(:variables) { {input: {planId: "unknown", addOnId: add_on.id, chargeModel: "standard", properties: {amount: "100"}}} }

      it "notifies nothing" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect_not_found(result)
        expect(invoice.reload.ready_to_be_refreshed).to be(false)
      end
    end
  end
end
