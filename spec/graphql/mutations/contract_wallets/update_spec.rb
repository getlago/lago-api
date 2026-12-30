# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::Update do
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
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:tax) { create(:tax, organization:, code: "vat_20") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) do
    create(
      :catalog_wallet,
      organization:,
      customer:,
      contract:,
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "Prepaid credits",
      currency: "USD",
      priority: 10,
      top_up_min_amount_cents: 500,
      balance_cents: 1_200
    )
  end
  let(:contract_wallet_id) { contract_wallet.id }
  let(:input) { {id: contract_wallet_id, name: "Renamed", priority: 20} }
  let(:mutation) do
    <<~GQL
      mutation($input: UpdateContractWalletInput!) {
        updateContractWallet(input: $input) {
          id code name invoiceDisplayName currency taxApplication priority
          topUpMinAmountCents topUpMaxAmountCents balanceCents ongoingBalanceCents
          scope { type feeTypes productCode withProductFilters productFilterCodes }
          taxes { id code }
          metadata { key value }
          contract { id status currency }
        }
      }
    GQL
  end
  let(:product_scope) do
    [{"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => false, "productFilterCodes" => nil}]
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  before do
    create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product", fee_type: nil, product:)
    create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet, tax:)
    create(:item_metadata, organization:, owner: contract_wallet, value: {"team" => "growth"})
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "changes only the sent fields and keeps the omitted taxes, scope and metadata" do
    expect(execution["data"]["updateContractWallet"]).to eq(
      "id" => contract_wallet.id,
      "code" => "ai_credits",
      "name" => "Renamed",
      "invoiceDisplayName" => "Prepaid credits",
      "currency" => "USD",
      "taxApplication" => "tax_on_consumption",
      "priority" => 20,
      "topUpMinAmountCents" => "500",
      "topUpMaxAmountCents" => nil,
      "balanceCents" => "1200",
      "ongoingBalanceCents" => "1200",
      "scope" => product_scope,
      "taxes" => [{"id" => tax.id, "code" => "vat_20"}],
      "metadata" => [{"key" => "team", "value" => "growth"}],
      "contract" => {"id" => contract.id, "status" => "active", "currency" => "USD"}
    )
    expect(contract_wallet.reload).to have_attributes(name: "Renamed", priority: 20, top_up_min_amount_cents: 500)
  end

  context "with every field, repeating the stored code, currency and tax application" do
    let(:other_tax) { create(:tax, organization:, code: "vat_10") }
    let(:input) do
      {
        id: contract_wallet_id,
        code: "ai_credits",
        name: "Credits",
        invoiceDisplayName: "Credits on invoice",
        currency: "USD",
        taxApplication: "tax_on_consumption",
        priority: 30,
        topUpMinAmountCents: "1000",
        topUpMaxAmountCents: "90000",
        taxCodes: [other_tax.code],
        scope: [{type: "contract", feeTypes: %w[fixed metered]}],
        metadata: [{key: "tier", value: "gold"}]
      }
    end

    it "accepts them and replaces the taxes, the scope and the metadata" do
      expect(execution["data"]["updateContractWallet"]).to eq(
        "id" => contract_wallet.id,
        "code" => "ai_credits",
        "name" => "Credits",
        "invoiceDisplayName" => "Credits on invoice",
        "currency" => "USD",
        "taxApplication" => "tax_on_consumption",
        "priority" => 30,
        "topUpMinAmountCents" => "1000",
        "topUpMaxAmountCents" => "90000",
        "balanceCents" => "1200",
        "ongoingBalanceCents" => "1200",
        "scope" => [
          {"type" => "contract", "feeTypes" => %w[fixed metered], "productCode" => nil, "withProductFilters" => nil, "productFilterCodes" => nil}
        ],
        "taxes" => [{"id" => other_tax.id, "code" => "vat_10"}],
        "metadata" => [{"key" => "tier", "value" => "gold"}],
        "contract" => {"id" => contract.id, "status" => "active", "currency" => "USD"}
      )
    end
  end

  context "with an empty scope" do
    let(:input) { {id: contract_wallet_id, scope: []} }

    it "clears the scope" do
      expect(execution["data"]["updateContractWallet"]["scope"]).to eq([])
      expect(contract_wallet.selectors.reload).to be_empty
    end
  end

  context "with a null metadata" do
    let(:input) { {id: contract_wallet_id, metadata: nil} }

    it "removes the metadata" do
      expect(execution["data"]["updateContractWallet"]["metadata"]).to be_nil
      expect(contract_wallet.reload.metadata).to be_nil
    end
  end

  context "with an empty metadata" do
    let(:input) { {id: contract_wallet_id, metadata: []} }

    it "empties the metadata" do
      expect(execution["data"]["updateContractWallet"]["metadata"]).to eq([])
      expect(contract_wallet.reload.metadata.value).to eq({})
    end
  end

  context "with a null scope and null tax codes" do
    let(:input) { {id: contract_wallet_id, scope: nil, taxCodes: nil} }

    it "keeps them" do
      response = execution["data"]["updateContractWallet"]

      expect(response["scope"]).to eq(product_scope)
      expect(response["taxes"]).to eq([{"id" => tax.id, "code" => "vat_20"}])
    end
  end

  [
    ["the code", {code: "credits"}, :code],
    ["the currency", {currency: "EUR"}, :currency],
    ["the tax application", {taxApplication: "tax_on_purchase"}, :taxApplication]
  ].each do |description, change, field|
    context "when #{description} changes" do
      let(:input) { {id: contract_wallet_id, priority: 20}.merge(change) }

      it "returns value_cannot_be_changed on #{field} and changes nothing" do
        expect { execution }.not_to change { contract_wallet.reload.attributes }

        expect_unprocessable_entity(execution, details: {field => ["value_cannot_be_changed"]})
      end
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "returns contract_not_live and changes nothing" do
        expect { execution }.not_to change { contract_wallet.reload.attributes }

        expect_forbidden_code("contract_not_live")
      end
    end
  end

  context "when the wallet belongs to another organization" do
    let(:other_wallet) { create(:catalog_wallet, name: "Other", priority: 7) }
    let(:contract_wallet_id) { other_wallet.id }

    it "returns a not found error and keeps the wallet" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
      expect(other_wallet.reload).to have_attributes(name: "Other", priority: 7)
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
      expect(contract_wallet.reload.name).to eq("AI credits")
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
      expect(contract_wallet.reload.name).to eq("AI credits")
    end
  end
end
