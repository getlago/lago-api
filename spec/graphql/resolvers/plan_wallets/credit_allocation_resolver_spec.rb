# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::PlanWallets::CreditAllocationResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {id: credit_allocation_id}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid") }
  let_it_be(:product) { create(:product, organization:, code: "llm") }
  let_it_be(:product_filter) { create(:product_filter, organization:, product:, code: "premium_model") }
  let_it_be(:credit_allocation) do
    create(
      :plan_wallet_credit_allocation,
      organization:,
      plan_wallet:,
      product: nil,
      product_filter:,
      code: "premium_credits",
      credit_amount_cents: 2_575,
      billing_cycles: 3,
      priority: 5
    )
  end

  let(:required_permission) { "plans:view" }
  let(:credit_allocation_id) { credit_allocation.id }
  let(:query) do
    <<~GQL
      query($id: ID!) {
        planWalletCreditAllocation(id: $id) {
          id walletId code trigger productCode productFilterCode
          creditAmount thresholdCredits purchaseAmountCents invoiceRequiresSuccessfulPayment
          billingCycles priority currency createdAt updatedAt
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:view"

  it "returns the credit allocation" do
    expect(execution["data"]["planWalletCreditAllocation"]).to eq(
      "id" => credit_allocation.id,
      "walletId" => plan_wallet.id,
      "code" => "premium_credits",
      "trigger" => "billing_cycle",
      # The product of its filter, as REST.
      "productCode" => "llm",
      "productFilterCode" => "premium_model",
      "creditAmount" => "25.75", # 2_575 cents in USD
      "thresholdCredits" => nil,
      "purchaseAmountCents" => nil,
      "invoiceRequiresSuccessfulPayment" => nil,
      "billingCycles" => 3,
      "priority" => 5,
      "currency" => "USD",
      "createdAt" => credit_allocation.created_at.iso8601,
      "updatedAt" => credit_allocation.updated_at.iso8601
    )
  end

  context "with an ongoing balance credit allocation" do
    let(:top_up_allocation) do
      create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "top_up", threshold_amount_cents: 1_234)
    end
    let(:credit_allocation_id) { top_up_allocation.id }

    it "returns its threshold and purchase amount" do
      expect(execution["data"]["planWalletCreditAllocation"]).to eq(
        "id" => top_up_allocation.id,
        "walletId" => plan_wallet.id,
        "code" => "top_up",
        "trigger" => "ongoing_balance",
        "productCode" => nil,
        "productFilterCode" => nil,
        "creditAmount" => "100.00", # 10_000 factory cents in USD
        "thresholdCredits" => "12.34", # 1_234 cents in USD
        "purchaseAmountCents" => "8000", # factory
        "invoiceRequiresSuccessfulPayment" => true,
        "billingCycles" => nil,
        "priority" => 50, # column default
        "currency" => "USD",
        "createdAt" => top_up_allocation.created_at.iso8601,
        "updatedAt" => top_up_allocation.updated_at.iso8601
      )
    end
  end

  context "when the credit allocation belongs to another organization" do
    let(:credit_allocation_id) { create(:plan_wallet_credit_allocation).id }

    it "returns a not found error" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
    end
  end

  context "when the credit allocation is deleted" do
    let(:credit_allocation_id) do
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "removed", deleted_at: Time.current).id
    end

    it "returns a not found error" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
    end
  end
end
