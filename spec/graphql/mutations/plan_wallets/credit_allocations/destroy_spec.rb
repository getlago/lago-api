# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::CreditAllocations::Destroy do
  subject(:execution) { destroy_credit_allocation }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid", currency: "USD") }

  let(:required_permission) { "plans:update" }
  let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, code: "monthly_credits") }
  let(:credit_allocation_id) { credit_allocation.id }
  let(:mutation) do
    <<~GQL
      mutation($input: DestroyPlanWalletCreditAllocationInput!) {
        destroyPlanWalletCreditAllocation(input: $input) { id code }
      }
    GQL
  end

  def destroy_credit_allocation
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {id: credit_allocation_id}}
    )
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "discards the credit allocation and returns it" do
    expect(execution["data"]["destroyPlanWalletCreditAllocation"]).to eq("id" => credit_allocation.id, "code" => "monthly_credits")
    expect(PlanWalletCreditAllocation.with_discarded.find(credit_allocation.id)).to be_discarded
  end

  context "when the mutation runs a second time" do
    before { destroy_credit_allocation }

    it "returns a not found error" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
    end
  end

  context "when the credit allocation belongs to another organization" do
    let(:credit_allocation_id) { create(:plan_wallet_credit_allocation).id }

    it "returns a not found error and keeps it" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
      expect(PlanWalletCreditAllocation.find(credit_allocation_id)).to be_kept
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error and keeps the credit allocation" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
      expect(credit_allocation.reload).to be_kept
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end
end
