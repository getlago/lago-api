# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractWalletResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {id: contract_wallet_id}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, :draft, organization:, customer:) }
  let_it_be(:contract_wallet) do
    create(
      :catalog_wallet,
      organization:,
      customer:,
      contract:,
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "AI prepaid credits",
      priority: 5,
      top_up_min_amount_cents: 500,
      top_up_max_amount_cents: 10_000,
      balance_cents: 2_500
    )
  end
  let_it_be(:standard_tax) { create(:tax, organization:, code: "vat_20") }
  let_it_be(:reduced_tax) { create(:tax, organization:, code: "vat_10") }

  let(:required_permission) { "contracts:view" }
  let(:contract_wallet_id) { contract_wallet.id }
  let(:query) do
    <<~GQL
      query($id: ID!) {
        contractWallet(id: $id) {
          id code name invoiceDisplayName currency taxApplication priority
          topUpMinAmountCents topUpMaxAmountCents balanceCents ongoingBalanceCents
          scope { type feeTypes productCode withProductFilters productFilterCodes }
          taxes { id code }
          metadata { key value }
          contract { id status currency }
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
    create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product", fee_type: nil, product:,
      created_at: 2.minutes.ago)
    create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, fee_type: "fixed", created_at: 1.minute.ago)

    create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet, tax: standard_tax, created_at: 2.hours.ago)
    create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet, tax: reduced_tax, created_at: 1.hour.ago)
    # A deleted tax is left out, as in REST.
    create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet,
      tax: create(:tax, organization:, code: "old_vat", deleted_at: Time.current), created_at: 30.minutes.ago)

    create(:item_metadata, organization:, owner: contract_wallet, value: {"team" => "growth", "tier" => nil})
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the wallet" do
    expect(execution["data"]["contractWallet"]).to eq(
      "id" => contract_wallet.id,
      "code" => "ai_credits",
      "name" => "AI credits",
      "invoiceDisplayName" => "AI prepaid credits",
      "currency" => "USD",
      "taxApplication" => "tax_on_consumption",
      "priority" => 5,
      "topUpMinAmountCents" => "500",
      "topUpMaxAmountCents" => "10000",
      "balanceCents" => "2500",
      # Never synced: the balance itself, as REST.
      "ongoingBalanceCents" => "2500",
      "scope" => [
        {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => false, "productFilterCodes" => nil},
        {"type" => "contract", "feeTypes" => ["fixed"], "productCode" => nil, "withProductFilters" => nil, "productFilterCodes" => nil}
      ],
      # Latest linked tax first, as REST.
      "taxes" => [{"id" => reduced_tax.id, "code" => "vat_10"}, {"id" => standard_tax.id, "code" => "vat_20"}],
      "metadata" => [{"key" => "team", "value" => "growth"}, {"key" => "tier", "value" => nil}],
      "contract" => {"id" => contract.id, "status" => "draft", "currency" => "USD"},
      "createdAt" => contract_wallet.created_at.iso8601,
      "updatedAt" => contract_wallet.updated_at.iso8601
    )
  end

  context "when the wallet belongs to another organization" do
    let(:contract_wallet_id) { create(:catalog_wallet).id }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let(:contract_wallet_id) { create(:catalog_wallet, organization:, customer:, contract:, deleted_at: Time.current).id }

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
