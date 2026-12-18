# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::Destroy do
  subject(:execution) { destroy_plan_wallet }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }

  let(:required_permission) { "plans:update" }
  let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits", currency: "USD") }
  let(:plan_wallet_id) { plan_wallet.id }
  let(:mutation) do
    <<~GQL
      mutation($input: DestroyPlanWalletInput!) {
        destroyPlanWallet(input: $input) { id code }
      }
    GQL
  end

  def destroy_plan_wallet
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {id: plan_wallet_id}}
    )
  end

  def list_plan_wallets
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: "plans:view",
      query: "query($planId: ID!) { planWallets(planId: $planId) { collection { id } metadata { totalCount } } }",
      variables: {planId: catalog_plan.id}
    )
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "returns the wallet template, which is no longer listed" do
    expect(execution["data"]["destroyPlanWallet"]).to eq("id" => plan_wallet.id, "code" => "ai_credits")
    expect(plan_wallet.reload).to be_discarded
    expect(list_plan_wallets["data"]["planWallets"]).to eq("collection" => [], "metadata" => {"totalCount" => 0})
  end

  context "with credit allocations and alerts" do
    let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization:, plan_wallet:) }
    let(:alert) { create(:plan_wallet_alert, organization:, plan_wallet:) }

    before do
      credit_allocation
      alert
    end

    it "discards the credit allocations and deletes the alerts" do
      expect(execution["errors"]).to be_nil
      expect(PlanWalletCreditAllocation.with_discarded.find(credit_allocation.id)).to be_discarded
      expect(UsageMonitoring::PlanWalletAlert.where(id: alert.id)).not_to exist
    end
  end

  context "when the mutation runs a second time" do
    before { destroy_plan_wallet }

    it "returns a not found error" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:plan_wallet_id) { create(:plan_wallet).id }

    it "returns a not found error and keeps it" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
      expect(PlanWallet.find(plan_wallet_id)).to be_kept
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
      expect(plan_wallet.reload).to be_kept
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end
end
