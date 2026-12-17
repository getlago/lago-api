# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::CatalogPlans::Destroy do
  subject(:result) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {input: {id: catalog_plan.id}}
    )
  end

  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:required_permission) { "plans:delete" }
  let(:catalog_plan) { create(:catalog_plan, organization:) }

  let(:query) do
    <<~GQL
      mutation($input: DestroyCatalogPlanInput!) {
        destroyCatalogPlan(input: $input) { id }
      }
    GQL
  end

  before { organization.enable_feature_flag!(:product_catalog) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:delete"

  it "soft deletes the catalog plan" do
    expect { result }.to change { catalog_plan.reload.discarded? }.from(false).to(true)
    expect(result["data"]["destroyCatalogPlan"]["id"]).to eq(catalog_plan.id)
  end

  context "with entitlements" do
    let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:) }
    let(:entitlement_value) { create(:entitlement_value, organization:, entitlement:) }
    let(:other_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:)) }

    before do
      entitlement_value
      other_entitlement
    end

    it "discards the plan's entitlements and their values only" do
      expect(result["data"]["destroyCatalogPlan"]["id"]).to eq(catalog_plan.id)
      expect(entitlement.reload).to be_discarded
      expect(entitlement_value.reload).to be_discarded
      expect(other_entitlement.reload).not_to be_discarded
    end
  end

  context "when a plan wallet credit allocation names the slice of a plan rate card" do
    let(:membership) { create(:membership, organization: create(:organization, feature_flags: %w[catalog_wallets])) }
    let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:) }
    let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }
    let(:credit_allocation) do
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product: plan_rate_card.rate_card.product)
    end

    before { credit_allocation }

    it "discards the plan with its wallets, credit allocations and rate cards" do
      expect(result["errors"]).to be_nil
      expect(result["data"]["destroyCatalogPlan"]["id"]).to eq(catalog_plan.id)
      expect(catalog_plan.reload).to be_discarded
      expect(plan_wallet.reload).to be_discarded
      expect(PlanWalletCreditAllocation.with_discarded.find(credit_allocation.id)).to be_discarded
      expect(plan_rate_card.reload).to be_discarded
    end

    it "destroys the wallets before the rate cards" do
      allow(PlanWallets::DestroyService).to receive(:call!).and_call_original
      allow(PlanRateCards::DestroyService).to receive(:call!).and_call_original

      expect(result["errors"]).to be_nil
      expect(PlanWallets::DestroyService).to have_received(:call!).with(plan_wallet:, emit_events: false).ordered
      expect(PlanRateCards::DestroyService).to have_received(:call!)
        .with(plan_rate_card:, emit_events: false, check_credit_allocations: false).ordered
    end
  end

  context "when the plan is attached to contracts" do
    before { create(:contract, organization:, catalog_plan:) }

    it "returns a validation error" do
      expect(result["errors"].first.dig("extensions", "code")).to eq("unprocessable_entity")
      expect(catalog_plan.reload).not_to be_discarded
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: organization.feature_flags - ["product_catalog"]) }

    it "returns a feature unavailable error" do
      expect(result["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
    end
  end
end
