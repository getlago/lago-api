# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractWallets::CreditAllocationsResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {contractWalletId: contract_wallet_id, page:, limit:, searchTerm: search_term}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "EUR") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "EUR") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }
  let_it_be(:monthly_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      organization:,
      catalog_wallet: contract_wallet,
      product:,
      code: "monthly_credits",
      credit_amount_cents: 1_050,
      billing_cycles: 3,
      priority: 10,
      created_at: 3.minutes.ago
    )
  end
  let_it_be(:unlimited_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      organization:,
      catalog_wallet: contract_wallet,
      product:,
      code: "unlimited_credits",
      billing_cycles: nil,
      priority: 20,
      created_at: 2.minutes.ago
    )
  end
  let_it_be(:top_up_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      :ongoing_balance,
      organization:,
      catalog_wallet: contract_wallet,
      code: "top_up",
      created_at: 1.minute.ago
    )
  end

  let(:required_permission) { "contracts:view" }
  let(:contract_wallet_id) { contract_wallet.id }
  let(:page) { nil }
  let(:limit) { nil }
  let(:search_term) { nil }
  let(:query) do
    <<~GQL
      query($contractWalletId: ID!, $page: Int, $limit: Int, $searchTerm: String) {
        contractWalletCreditAllocations(contractWalletId: $contractWalletId, page: $page, limit: $limit, searchTerm: $searchTerm) {
          collection {
            id walletId code trigger productCode productFilterCode
            creditAmount thresholdCredits purchaseAmountCents invoiceRequiresSuccessfulPayment
            billingCycles grantedBillingCycles remainingBillingCycles priority currency createdAt updatedAt
          }
          metadata { currentPage totalCount }
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def create_grant(credit_allocation, *traits, source_cycle_started_at:)
    create(
      :catalog_wallet_transaction,
      :billing_cycle_grant,
      *traits,
      organization:,
      catalog_wallet: contract_wallet,
      credit_allocation:,
      source_cycle_started_at:
    )
  end

  before_all do
    # A settled and a pending grant count; a failed grant does not.
    create_grant(monthly_allocation, source_cycle_started_at: 2.months.ago.beginning_of_month)
    create_grant(monthly_allocation, :pending, source_cycle_started_at: 1.month.ago.beginning_of_month)
    create_grant(monthly_allocation, :failed, source_cycle_started_at: Time.current.beginning_of_month)
    create_grant(unlimited_allocation, source_cycle_started_at: Time.current.beginning_of_month)

    # Neither a deleted allocation of the wallet nor an allocation of another wallet is listed.
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "removed", deleted_at: Time.current)
    other_wallet = create(:catalog_wallet, organization:, customer:, contract:, code: "other")
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: other_wallet, product:, code: "other_rule")
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the kept credit allocations of the wallet, newest first, with their grant counts" do
    response = execution["data"]["contractWalletCreditAllocations"]

    # The values REST renders for the same allocations (spec/requests/api/v2/contract_wallets/credit_allocations_controller_spec.rb).
    expect(response["collection"]).to eq([
      {
        "id" => top_up_allocation.id,
        "walletId" => contract_wallet.id,
        "code" => "top_up",
        "trigger" => "ongoing_balance",
        "productCode" => nil,
        "productFilterCode" => nil,
        "creditAmount" => "100.00", # 10_000 factory cents in EUR
        "thresholdCredits" => "20.00", # 2_000 factory cents in EUR
        "purchaseAmountCents" => "8000", # factory
        "invoiceRequiresSuccessfulPayment" => true,
        "billingCycles" => nil,
        "grantedBillingCycles" => nil, # ongoing_balance
        "remainingBillingCycles" => nil,
        "priority" => 50, # column default
        "currency" => "EUR",
        "createdAt" => top_up_allocation.created_at.iso8601,
        "updatedAt" => top_up_allocation.updated_at.iso8601
      },
      {
        "id" => unlimited_allocation.id,
        "walletId" => contract_wallet.id,
        "code" => "unlimited_credits",
        "trigger" => "billing_cycle",
        "productCode" => "api_calls",
        "productFilterCode" => nil,
        "creditAmount" => "100.00", # 10_000 factory cents in EUR
        "thresholdCredits" => nil,
        "purchaseAmountCents" => nil,
        "invoiceRequiresSuccessfulPayment" => nil,
        "billingCycles" => nil,
        "grantedBillingCycles" => 1,
        "remainingBillingCycles" => nil, # unlimited
        "priority" => 20,
        "currency" => "EUR",
        "createdAt" => unlimited_allocation.created_at.iso8601,
        "updatedAt" => unlimited_allocation.updated_at.iso8601
      },
      {
        "id" => monthly_allocation.id,
        "walletId" => contract_wallet.id,
        "code" => "monthly_credits",
        "trigger" => "billing_cycle",
        "productCode" => "api_calls",
        "productFilterCode" => nil,
        "creditAmount" => "10.50", # 1_050 cents in EUR
        "thresholdCredits" => nil,
        "purchaseAmountCents" => nil,
        "invoiceRequiresSuccessfulPayment" => nil,
        "billingCycles" => 3,
        "grantedBillingCycles" => 2, # settled + pending, the failed grant is not counted
        "remainingBillingCycles" => 1, # 3 cycles - 2 granted
        "priority" => 10,
        "currency" => "EUR",
        "createdAt" => monthly_allocation.created_at.iso8601,
        "updatedAt" => monthly_allocation.updated_at.iso8601
      }
    ])
    expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 3)
  end

  context "with allocations on products and product filters that have grants", :bullet do
    before do
      # NOTE: The list reuses the REST relation, which preloads the contract and customer that only the REST serializer renders
      Bullet.add_safelist(type: :unused_eager_loading, class_name: "CatalogWallet", association: :contract)
      Bullet.add_safelist(type: :unused_eager_loading, class_name: "CatalogWallet", association: :customer)

      product_filter = create(:product_filter, organization:, product: create(:product, organization:, code: "llm"), code: "premium_model")
      premium = create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product: nil, product_filter:,
        code: "premium_credits", billing_cycles: 4)
      storage = create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet,
        product: create(:product, organization:, code: "storage"), code: "storage_credits", billing_cycles: 2)
      create_grant(premium, source_cycle_started_at: Time.current.beginning_of_month)
      create_grant(storage, source_cycle_started_at: Time.current.beginning_of_month)
    end

    it "does not trigger N+1 queries" do
      collection = execution["data"]["contractWalletCreditAllocations"]["collection"]

      expect(collection.map { it.values_at("code", "productCode", "productFilterCode", "grantedBillingCycles", "remainingBillingCycles") })
        .to match_array([
          ["storage_credits", "storage", nil, 1, 1], # 2 cycles - 1 granted
          ["premium_credits", "llm", "premium_model", 1, 3], # 4 cycles - 1 granted
          ["top_up", nil, nil, nil, nil],
          ["unlimited_credits", "api_calls", nil, 1, nil],
          ["monthly_credits", "api_calls", nil, 2, 1]
        ])
    end
  end

  context "with a search term" do
    let(:search_term) { "MONTHLY" }

    it "returns only the credit allocations whose code contains it, ignoring case" do
      response = execution["data"]["contractWalletCreditAllocations"]

      expect(response["collection"].pluck("id")).to eq([monthly_allocation.id])
      expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 1)
    end
  end

  context "with pagination" do
    let(:page) { 2 }
    let(:limit) { 1 }

    it "returns the requested page" do
      response = execution["data"]["contractWalletCreditAllocations"]

      expect(response["collection"].pluck("id")).to eq([unlimited_allocation.id])
      expect(response["metadata"]).to eq("currentPage" => 2, "totalCount" => 3)
    end
  end

  context "when the wallet does not exist" do
    let(:contract_wallet_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let(:contract_wallet_id) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "removed", deleted_at: Time.current).id
    end

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:contract_wallet_id) { create(:catalog_wallet_credit_allocation).catalog_wallet_id }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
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
