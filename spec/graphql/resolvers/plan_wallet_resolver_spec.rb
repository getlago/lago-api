# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::PlanWalletResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {id: plan_wallet_id}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
  let_it_be(:plan_wallet) do
    create(
      :plan_wallet,
      organization:,
      catalog_plan:,
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "AI prepaid credits",
      priority: 5,
      top_up_min_amount_cents: 500,
      top_up_max_amount_cents: 10_000
    )
  end
  let_it_be(:standard_tax) { create(:tax, organization:, code: "vat_20") }
  let_it_be(:reduced_tax) { create(:tax, organization:, code: "vat_10") }

  let(:required_permission) { "plans:view" }
  let(:plan_wallet_id) { plan_wallet.id }
  let(:query) do
    <<~GQL
      query($id: ID!) {
        planWallet(id: $id) {
          id code name invoiceDisplayName currency taxApplication priority
          topUpMinAmountCents topUpMaxAmountCents
          scope { type feeTypes productCode withProductFilters productFilterCodes }
          taxes { id code }
          metadata { key value }
          createdAt updatedAt
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  before_all do
    product = create(:product, organization:, code: "api_calls")
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil, product:,
      created_at: 3.minutes.ago)
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil,
      product: create(:product, organization:, code: "storage"), with_product_filters: true, created_at: 2.minutes.ago)
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product_filters", fee_type: nil,
      product_filter: create(:product_filter, organization:, product:, code: "premium_model"), created_at: 1.minute.ago)
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, fee_type: "fixed")

    create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:, tax: standard_tax, created_at: 2.hours.ago)
    create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:, tax: reduced_tax, created_at: 1.hour.ago)
    # A deleted tax is left out, as in REST.
    create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:,
      tax: create(:tax, organization:, code: "old_vat", deleted_at: Time.current), created_at: 30.minutes.ago)

    create(:item_metadata, organization:, owner: plan_wallet, value: {"team" => "growth", "tier" => nil})
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:view"

  it "returns the wallet" do
    expect(execution["data"]["planWallet"]).to eq(
      "id" => plan_wallet.id,
      "code" => "ai_credits",
      "name" => "AI credits",
      "invoiceDisplayName" => "AI prepaid credits",
      "currency" => "USD",
      "taxApplication" => "tax_on_consumption",
      "priority" => 5,
      "topUpMinAmountCents" => "500",
      "topUpMaxAmountCents" => "10000",
      # The entries REST renders for the same selectors (spec/requests/api/v2/plan_wallets_controller_spec.rb).
      "scope" => [
        {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => false, "productFilterCodes" => nil},
        {"type" => "contract", "feeTypes" => nil, "productCode" => "storage", "withProductFilters" => true, "productFilterCodes" => nil},
        {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => nil, "productFilterCodes" => ["premium_model"]},
        {"type" => "contract", "feeTypes" => ["fixed"], "productCode" => nil, "withProductFilters" => nil, "productFilterCodes" => nil}
      ],
      # Latest linked tax first, as REST.
      "taxes" => [{"id" => reduced_tax.id, "code" => "vat_10"}, {"id" => standard_tax.id, "code" => "vat_20"}],
      "metadata" => [{"key" => "team", "value" => "growth"}, {"key" => "tier", "value" => nil}],
      "createdAt" => plan_wallet.created_at.iso8601,
      "updatedAt" => plan_wallet.updated_at.iso8601
    )
  end

  context "when the wallet belongs to another organization" do
    let(:plan_wallet_id) { create(:plan_wallet).id }

    it "returns a not found error" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let(:plan_wallet_id) { create(:plan_wallet, organization:, catalog_plan:, deleted_at: Time.current).id }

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
