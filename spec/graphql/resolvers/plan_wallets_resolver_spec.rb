# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::PlanWalletsResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {planId: plan_id, page:, limit:, searchTerm: search_term}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }
  let_it_be(:older_wallet) do
    create(:plan_wallet, organization:, catalog_plan:, code: "support_credits", name: nil, priority: 20, created_at: 2.days.ago)
  end
  let_it_be(:newer_wallet) do
    create(
      :plan_wallet,
      organization:,
      catalog_plan:,
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "AI prepaid credits",
      tax_application: "tax_on_purchase",
      priority: 10,
      top_up_min_amount_cents: 1_000,
      top_up_max_amount_cents: 5_000_000_000,
      created_at: 1.day.ago
    )
  end
  let_it_be(:standard_tax) { create(:tax, organization:, code: "vat_20") }
  let_it_be(:reduced_tax) { create(:tax, organization:, code: "vat_10") }

  let(:required_permission) { "plans:view" }
  let(:plan_id) { catalog_plan.id }
  let(:page) { nil }
  let(:limit) { nil }
  let(:search_term) { nil }
  let(:query) do
    <<~GQL
      query($planId: ID!, $page: Int, $limit: Int, $searchTerm: String) {
        planWallets(planId: $planId, page: $page, limit: $limit, searchTerm: $searchTerm) {
          collection {
            id code name invoiceDisplayName currency taxApplication priority
            topUpMinAmountCents topUpMaxAmountCents
            scope { type feeTypes productCode withProductFilters productFilterCodes }
            taxes { id code }
            metadata { key value }
            createdAt updatedAt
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
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: newer_wallet, created_at: 3.minutes.ago)
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: newer_wallet, selector_type: "product", fee_type: nil, product:,
      created_at: 2.minutes.ago)
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: newer_wallet, selector_type: "product_filters", fee_type: nil,
      product_filter: create(:product_filter, organization:, product:, code: "premium_model"), created_at: 1.minute.ago)

    create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet: newer_wallet, tax: standard_tax, created_at: 2.hours.ago)
    create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet: newer_wallet, tax: reduced_tax, created_at: 1.hour.ago)

    create(:item_metadata, organization:, owner: newer_wallet, value: {"team" => "growth"})

    # Neither a deleted wallet of the plan nor a wallet of another plan is listed.
    create(:plan_wallet, organization:, catalog_plan:, deleted_at: Time.current)
    create(:plan_wallet, organization:, catalog_plan: create(:catalog_plan, organization:))
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:view"

  it "returns the kept wallets of the plan, newest first" do
    response = execution["data"]["planWallets"]

    expect(response["collection"]).to eq([
      {
        "id" => newer_wallet.id,
        "code" => "ai_credits",
        "name" => "AI credits",
        "invoiceDisplayName" => "AI prepaid credits",
        "currency" => "EUR",
        "taxApplication" => "tax_on_purchase",
        "priority" => 10,
        "topUpMinAmountCents" => "1000",
        "topUpMaxAmountCents" => "5000000000",
        # The entries REST renders for the same selectors (spec/requests/api/v2/plan_wallets_controller_spec.rb).
        "scope" => [
          {"type" => "contract", "feeTypes" => ["metered"], "productCode" => nil, "withProductFilters" => nil, "productFilterCodes" => nil},
          {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => false, "productFilterCodes" => nil},
          {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => nil, "productFilterCodes" => ["premium_model"]}
        ],
        # Latest linked tax first, as REST.
        "taxes" => [{"id" => reduced_tax.id, "code" => "vat_10"}, {"id" => standard_tax.id, "code" => "vat_20"}],
        "metadata" => [{"key" => "team", "value" => "growth"}],
        "createdAt" => newer_wallet.created_at.iso8601,
        "updatedAt" => newer_wallet.updated_at.iso8601
      },
      {
        "id" => older_wallet.id,
        "code" => "support_credits",
        "name" => nil,
        "invoiceDisplayName" => nil,
        "currency" => "EUR",
        "taxApplication" => "tax_on_consumption",
        "priority" => 20,
        "topUpMinAmountCents" => nil,
        "topUpMaxAmountCents" => nil,
        "scope" => [],
        "taxes" => [],
        "metadata" => nil,
        "createdAt" => older_wallet.created_at.iso8601,
        "updatedAt" => older_wallet.updated_at.iso8601
      }
    ])
    expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 2)
  end

  it "does not trigger N+1 queries", :bullet do
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: older_wallet, created_at: 3.minutes.ago)
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: older_wallet, selector_type: "product", fee_type: nil, product:,
      created_at: 2.minutes.ago)
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: older_wallet, selector_type: "product_filters", fee_type: nil,
      product_filter: create(:product_filter, organization:, product:, code: "basic_model"), created_at: 1.minute.ago)
    create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet: older_wallet, tax: standard_tax)
    create(:item_metadata, organization:, owner: older_wallet, value: {"team" => "support"})

    tables = %w[catalog_wallet_selectors products product_filters catalog_wallet_applied_taxes taxes item_metadata]
    queries = tables.index_with(0)
    count_queries = ->(*, event) { tables.each { |table| queries[table] += 1 if event[:sql].include?(%(FROM "#{table}")) } }

    collection = ActiveSupport::Notifications.subscribed(count_queries, "sql.active_record") do
      execution["data"]["planWallets"]["collection"]
    end

    expect(collection.map { [it["code"], it["scope"].size, it["taxes"].size, it["metadata"].size] })
      .to eq([["ai_credits", 3, 2, 1], ["support_credits", 3, 1, 1]])
    # One query per table for the whole page, not one per wallet.
    expect(queries).to eq(tables.index_with(1))
  end

  context "with a search term" do
    let(:search_term) { "support" }

    it "returns only the wallets whose name or code contains it" do
      response = execution["data"]["planWallets"]

      expect(response["collection"].pluck("id")).to eq([older_wallet.id])
      expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 1)
    end
  end

  context "with pagination" do
    let(:page) { 2 }
    let(:limit) { 1 }

    it "returns the requested page" do
      response = execution["data"]["planWallets"]

      expect(response["collection"].pluck("id")).to eq([older_wallet.id])
      expect(response["metadata"]).to eq("currentPage" => 2, "totalCount" => 2)
    end
  end

  context "with wallets created at the same time" do
    let(:plan_id) { tied_plan.id }
    let(:tied_plan) { create(:catalog_plan, organization:) }
    let(:created_at) { 1.hour.ago.change(usec: 0) }
    let(:tied_wallets) { create_list(:plan_wallet, 2, organization:, catalog_plan: tied_plan, created_at:) }

    before { tied_wallets }

    it "orders them by id descending, as REST" do
      expect(execution["data"]["planWallets"]["collection"].pluck("id")).to eq(tied_wallets.map(&:id).sort.reverse)
    end
  end

  context "when the plan does not exist" do
    let(:plan_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {plan: ["not_found"]})
    end
  end

  context "when the plan belongs to another organization" do
    let(:plan_id) { create(:plan_wallet).catalog_plan_id }

    it "returns a not found error" do
      expect_not_found(execution, details: {plan: ["not_found"]})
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
