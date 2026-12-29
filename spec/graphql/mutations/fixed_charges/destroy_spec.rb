# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::FixedCharges::Destroy, type: :graphql do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "charges:delete" }
  let(:organization) { membership.organization }
  let(:fixed_charge) { create(:fixed_charge, plan:, add_on:) }
  let(:mutation) do
    <<~GQL
      mutation($input: DestroyFixedChargeInput!) {
        destroyFixedCharge(input: $input) {
          id
        }
      }
    GQL
  end

  let_it_be(:membership, refind: true) { create_default(:membership) }
  let_it_be(:plan, refind: true) { create_default(:plan, organization:) }
  let_it_be(:add_on, refind: true) { create_default(:add_on, organization:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "charges:delete"

  it "destroys a fixed charge" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          id: fixed_charge.id
        }
      }
    )

    result_data = result["data"]["destroyFixedCharge"]

    expect(result_data["id"]).to eq(fixed_charge.id)
    expect(fixed_charge.reload.deleted_at).to be_present
  end

  context "with cascade_updates" do
    let(:child_plan) { create(:plan, organization:, parent: plan) }
    let(:child_fixed_charge) { create(:fixed_charge, plan: child_plan, organization:, add_on:, parent: fixed_charge) }

    before { child_fixed_charge }

    it "cascades the deletion to children" do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: fixed_charge.id,
            cascadeUpdates: true
          }
        }
      )

      expect(FixedCharges::DestroyChildrenJob).to have_been_enqueued.with(fixed_charge.id)
    end
  end

  context "when fixed charge does not exist" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            id: "unknown"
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

    let(:variables) { {input: {id: fixed_charge.id}} }

    it "notifies the plan update like a plan-level write" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan.updated", plan)

      expect(result["data"]["destroyFixedCharge"]["id"]).to be_present
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      expect(Plans::FlagDraftInvoicesForRefreshJob).to have_been_enqueued.with(plan.id)
    end

    context "when the write fails" do
      let(:variables) { {input: {id: "unknown"}} }

      it "notifies nothing" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect_not_found(result)
        expect(Plans::FlagDraftInvoicesForRefreshJob).not_to have_been_enqueued
      end
    end
  end
end
