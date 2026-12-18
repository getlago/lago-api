# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractWallets::CreditAllocationResolver do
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
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD") }
  let_it_be(:product) { create(:product, organization:, code: "llm") }
  let_it_be(:product_filter) { create(:product_filter, organization:, product:, code: "premium_model") }
  let_it_be(:credit_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      organization:,
      catalog_wallet: contract_wallet,
      product: nil,
      product_filter:,
      code: "premium_credits",
      credit_amount_cents: 2_575,
      billing_cycles: 3,
      priority: 5
    )
  end

  let(:required_permission) { "contracts:view" }
  let(:credit_allocation_id) { credit_allocation.id }
  let(:query) do
    <<~GQL
      query($id: ID!) {
        contractWalletCreditAllocation(id: $id) {
          id walletId code trigger productCode productFilterCode
          creditAmount thresholdCredits purchaseAmountCents invoiceRequiresSuccessfulPayment
          billingCycles grantedBillingCycles remainingBillingCycles priority currency createdAt updatedAt
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def create_grant(allocation, *traits, source_cycle_started_at:)
    create(
      :catalog_wallet_transaction,
      :billing_cycle_grant,
      *traits,
      organization:,
      catalog_wallet: contract_wallet,
      credit_allocation: allocation,
      source_cycle_started_at:
    )
  end

  before_all do
    # A settled and a pending grant count; a failed grant does not.
    create_grant(credit_allocation, source_cycle_started_at: 2.months.ago.beginning_of_month)
    create_grant(credit_allocation, :pending, source_cycle_started_at: 1.month.ago.beginning_of_month)
    create_grant(credit_allocation, :failed, source_cycle_started_at: Time.current.beginning_of_month)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the credit allocation with its grant counts" do
    expect(execution["data"]["contractWalletCreditAllocation"]).to eq(
      "id" => credit_allocation.id,
      "walletId" => contract_wallet.id,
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
      "grantedBillingCycles" => 2, # settled + pending, the failed grant is not counted
      "remainingBillingCycles" => 1, # 3 cycles - 2 granted
      "priority" => 5,
      "currency" => "USD",
      "createdAt" => credit_allocation.created_at.iso8601,
      "updatedAt" => credit_allocation.updated_at.iso8601
    )
  end

  context "with an unlimited billing_cycle credit allocation" do
    let(:unlimited_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "unlimited", billing_cycles: nil)
    end
    let(:credit_allocation_id) { unlimited_allocation.id }

    before { create_grant(unlimited_allocation, source_cycle_started_at: Time.current.beginning_of_month) }

    it "returns its grants and no remaining cycles" do
      expect(execution["data"]["contractWalletCreditAllocation"]).to include(
        "billingCycles" => nil,
        "grantedBillingCycles" => 1,
        "remainingBillingCycles" => nil
      )
    end
  end

  context "with an ongoing balance credit allocation" do
    let(:top_up_allocation) do
      create(
        :catalog_wallet_credit_allocation,
        :ongoing_balance,
        organization:,
        catalog_wallet: contract_wallet,
        code: "top_up",
        threshold_amount_cents: 1_234
      )
    end
    let(:credit_allocation_id) { top_up_allocation.id }

    it "returns its threshold and purchase amount, without grant counts" do
      expect(execution["data"]["contractWalletCreditAllocation"]).to eq(
        "id" => top_up_allocation.id,
        "walletId" => contract_wallet.id,
        "code" => "top_up",
        "trigger" => "ongoing_balance",
        "productCode" => nil,
        "productFilterCode" => nil,
        "creditAmount" => "100.00", # 10_000 factory cents in USD
        "thresholdCredits" => "12.34", # 1_234 cents in USD
        "purchaseAmountCents" => "8000", # factory
        "invoiceRequiresSuccessfulPayment" => true,
        "billingCycles" => nil,
        "grantedBillingCycles" => nil,
        "remainingBillingCycles" => nil,
        "priority" => 50, # column default
        "currency" => "USD",
        "createdAt" => top_up_allocation.created_at.iso8601,
        "updatedAt" => top_up_allocation.updated_at.iso8601
      )
    end
  end

  context "when the credit allocation belongs to another organization" do
    let(:credit_allocation_id) { create(:catalog_wallet_credit_allocation).id }

    it "returns a not found error" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
    end
  end

  context "when the credit allocation is deleted" do
    let(:credit_allocation_id) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "removed",
        deleted_at: Time.current).id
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
