# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::PlanWallets::CreditAllocationsResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {planWalletId: plan_wallet_id, page:, limit:, searchTerm: search_term}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }
  let_it_be(:monthly_allocation) do
    create(
      :plan_wallet_credit_allocation,
      organization:,
      plan_wallet:,
      product:,
      code: "monthly_credits",
      credit_amount_cents: 1_050,
      billing_cycles: 6,
      priority: 10,
      created_at: 2.minutes.ago
    )
  end
  let_it_be(:top_up_allocation) do
    create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "top_up", created_at: 1.minute.ago)
  end

  let(:required_permission) { "plans:view" }
  let(:plan_wallet_id) { plan_wallet.id }
  let(:page) { nil }
  let(:limit) { nil }
  let(:search_term) { nil }
  let(:query) do
    <<~GQL
      query($planWalletId: ID!, $page: Int, $limit: Int, $searchTerm: String) {
        planWalletCreditAllocations(planWalletId: $planWalletId, page: $page, limit: $limit, searchTerm: $searchTerm) {
          collection {
            id walletId code trigger productCode productFilterCode
            creditAmount thresholdCredits purchaseAmountCents invoiceRequiresSuccessfulPayment
            billingCycles priority currency createdAt updatedAt
          }
          metadata { currentPage totalCount }
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  before_all do
    # Neither a deleted allocation of the wallet nor an allocation of another wallet is listed.
    create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "removed", deleted_at: Time.current)
    create(:plan_wallet_credit_allocation, organization:, plan_wallet: create(:plan_wallet, organization:, catalog_plan:), product:)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:view"

  it "returns the kept credit allocations of the wallet, newest first" do
    response = execution["data"]["planWalletCreditAllocations"]

    # The values REST renders for the same allocations (spec/requests/api/v2/plan_wallets/credit_allocations_controller_spec.rb).
    expect(response["collection"]).to eq([
      {
        "id" => top_up_allocation.id,
        "walletId" => plan_wallet.id,
        "code" => "top_up",
        "trigger" => "ongoing_balance",
        "productCode" => nil,
        "productFilterCode" => nil,
        "creditAmount" => "100.00", # 10_000 factory cents in EUR
        "thresholdCredits" => "20.00", # 2_000 factory cents in EUR
        "purchaseAmountCents" => "8000", # factory
        "invoiceRequiresSuccessfulPayment" => true,
        "billingCycles" => nil,
        "priority" => 50, # column default
        "currency" => "EUR",
        "createdAt" => top_up_allocation.created_at.iso8601,
        "updatedAt" => top_up_allocation.updated_at.iso8601
      },
      {
        "id" => monthly_allocation.id,
        "walletId" => plan_wallet.id,
        "code" => "monthly_credits",
        "trigger" => "billing_cycle",
        "productCode" => "api_calls",
        "productFilterCode" => nil,
        "creditAmount" => "10.50", # 1_050 cents in EUR
        "thresholdCredits" => nil,
        "purchaseAmountCents" => nil,
        "invoiceRequiresSuccessfulPayment" => nil,
        "billingCycles" => 6,
        "priority" => 10,
        "currency" => "EUR",
        "createdAt" => monthly_allocation.created_at.iso8601,
        "updatedAt" => monthly_allocation.updated_at.iso8601
      }
    ])
    expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 2)
  end

  context "with allocations on products and product filters", :bullet do
    before do
      # NOTE: The list reuses the REST relation, which preloads the plan that only the REST serializer renders
      Bullet.add_safelist(type: :unused_eager_loading, class_name: "PlanWallet", association: :catalog_plan)

      product_filter = create(:product_filter, organization:, product: create(:product, organization:, code: "llm"), code: "premium_model")
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product: nil, product_filter:, code: "premium_credits")
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product: create(:product, organization:, code: "storage"),
        code: "storage_credits")
    end

    it "does not trigger N+1 queries" do
      collection = execution["data"]["planWalletCreditAllocations"]["collection"]

      expect(collection.map { it.values_at("code", "productCode", "productFilterCode", "currency") }).to match_array([
        ["storage_credits", "storage", nil, "EUR"],
        ["premium_credits", "llm", "premium_model", "EUR"],
        ["top_up", nil, nil, "EUR"],
        ["monthly_credits", "api_calls", nil, "EUR"]
      ])
    end
  end

  context "with a search term" do
    let(:search_term) { "MONTHLY" }

    it "returns only the credit allocations whose code contains it, ignoring case" do
      response = execution["data"]["planWalletCreditAllocations"]

      expect(response["collection"].pluck("id")).to eq([monthly_allocation.id])
      expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 1)
    end
  end

  context "with pagination" do
    let(:page) { 2 }
    let(:limit) { 1 }

    it "returns the requested page" do
      response = execution["data"]["planWalletCreditAllocations"]

      expect(response["collection"].pluck("id")).to eq([monthly_allocation.id])
      expect(response["metadata"]).to eq("currentPage" => 2, "totalCount" => 2)
    end
  end

  context "when the wallet does not exist" do
    let(:plan_wallet_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:plan_wallet_id) { create(:plan_wallet_credit_allocation).plan_wallet_id }

    it "returns a not found error" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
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
