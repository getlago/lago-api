# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::Update do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
  let_it_be(:tax) { create(:tax, organization:, code: "vat_20") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }

  let(:required_permission) { "plans:update" }
  let(:plan_wallet) do
    create(
      :plan_wallet,
      organization:,
      catalog_plan:,
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "Prepaid credits",
      currency: "USD",
      priority: 10,
      top_up_min_amount_cents: 500
    )
  end
  let(:plan_wallet_id) { plan_wallet.id }
  let(:input) { {id: plan_wallet_id, name: "Renamed", priority: 20} }
  let(:mutation) do
    <<~GQL
      mutation($input: UpdatePlanWalletInput!) {
        updatePlanWallet(input: $input) {
          id code name invoiceDisplayName currency taxApplication priority
          topUpMinAmountCents topUpMaxAmountCents
          scope { type feeTypes productCode withProductFilters productFilterCodes }
          taxes { id code }
          metadata { key value }
        }
      }
    GQL
  end
  let(:product_scope) do
    [{"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => false, "productFilterCodes" => nil}]
  end

  before do
    create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil, product:)
    create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:, tax:)
    create(:item_metadata, organization:, owner: plan_wallet, value: {"team" => "growth"})
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "changes only the sent fields and keeps the omitted taxes, scope and metadata" do
    expect(execution["data"]["updatePlanWallet"]).to eq(
      "id" => plan_wallet.id,
      "code" => "ai_credits",
      "name" => "Renamed",
      "invoiceDisplayName" => "Prepaid credits",
      "currency" => "USD",
      "taxApplication" => "tax_on_consumption",
      "priority" => 20,
      "topUpMinAmountCents" => "500",
      "topUpMaxAmountCents" => nil,
      "scope" => product_scope,
      "taxes" => [{"id" => tax.id, "code" => "vat_20"}],
      "metadata" => [{"key" => "team", "value" => "growth"}]
    )
    expect(plan_wallet.reload).to have_attributes(name: "Renamed", priority: 20, top_up_min_amount_cents: 500)
  end

  context "with every field" do
    let(:other_tax) { create(:tax, organization:, code: "vat_10") }
    let(:input) do
      {
        id: plan_wallet_id,
        code: "credits",
        name: "Credits",
        invoiceDisplayName: "Credits on invoice",
        currency: "USD",
        taxApplication: "tax_on_purchase",
        priority: 30,
        topUpMinAmountCents: "1000",
        topUpMaxAmountCents: "90000",
        taxCodes: [other_tax.code],
        scope: [{type: "contract", feeTypes: %w[fixed metered]}],
        metadata: [{key: "tier", value: "gold"}]
      }
    end

    it "replaces the taxes, the scope and the metadata" do
      expect(execution["data"]["updatePlanWallet"]).to eq(
        "id" => plan_wallet.id,
        "code" => "credits",
        "name" => "Credits",
        "invoiceDisplayName" => "Credits on invoice",
        "currency" => "USD",
        "taxApplication" => "tax_on_purchase",
        "priority" => 30,
        "topUpMinAmountCents" => "1000",
        "topUpMaxAmountCents" => "90000",
        "scope" => [
          {"type" => "contract", "feeTypes" => %w[fixed metered], "productCode" => nil, "withProductFilters" => nil, "productFilterCodes" => nil}
        ],
        "taxes" => [{"id" => other_tax.id, "code" => "vat_10"}],
        "metadata" => [{"key" => "tier", "value" => "gold"}]
      )
    end
  end

  context "with an empty scope" do
    let(:input) { {id: plan_wallet_id, scope: []} }

    it "clears the scope" do
      expect(execution["data"]["updatePlanWallet"]["scope"]).to eq([])
      expect(plan_wallet.selectors.reload).to be_empty
    end
  end

  context "with a null scope and null tax codes" do
    let(:input) { {id: plan_wallet_id, scope: nil, taxCodes: nil} }

    it "keeps them" do
      response = execution["data"]["updatePlanWallet"]

      expect(response["scope"]).to eq(product_scope)
      expect(response["taxes"]).to eq([{"id" => tax.id, "code" => "vat_20"}])
    end
  end

  context "with a null metadata" do
    let(:input) { {id: plan_wallet_id, metadata: nil} }

    it "removes the metadata" do
      expect(execution["data"]["updatePlanWallet"]["metadata"]).to be_nil
      expect(plan_wallet.reload.metadata).to be_nil
    end
  end

  context "with a null priority" do
    let(:input) { {id: plan_wallet_id, priority: nil} }

    it "returns value_is_invalid on priority and keeps it" do
      expect_unprocessable_entity(execution, details: {priority: ["value_is_invalid"]})
      expect(plan_wallet.reload.priority).to eq(10)
    end
  end

  context "with a currency other than the plan's" do
    let(:input) { {id: plan_wallet_id, currency: "EUR"} }

    it "returns currency_does_not_match on currency and keeps it" do
      expect_unprocessable_entity(execution, details: {currency: ["currency_does_not_match"]})
      expect(plan_wallet.reload.currency).to eq("USD")
    end
  end

  context "when the plan has a contract" do
    let(:input) { {id: plan_wallet_id, code: "credits"} }

    before { create(:contract, organization:, catalog_plan:) }

    it "returns plan_locked on a new code" do
      expect_unprocessable_entity(execution, details: {code: ["plan_locked"]})
      expect(plan_wallet.reload.code).to eq("ai_credits")
    end
  end

  context "when the wallet belongs to another organization" do
    let(:other_wallet) { create(:plan_wallet, name: "Other", priority: 7) }
    let(:plan_wallet_id) { other_wallet.id }

    it "returns a not found error and keeps the wallet" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
      expect(other_wallet.reload).to have_attributes(name: "Other", priority: 7)
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end
end
