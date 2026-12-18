# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::CreditAllocations::Destroy do
  subject(:execution) { destroy_credit_allocation }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD") }
  let(:required_permission) { "contracts:update" }
  let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "monthly_credits") }
  let(:credit_allocation_id) { credit_allocation.id }
  let(:mutation) do
    <<~GQL
      mutation($input: DestroyContractWalletCreditAllocationInput!) {
        destroyContractWalletCreditAllocation(input: $input) { id walletId code }
      }
    GQL
  end

  def destroy_credit_allocation
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {id: credit_allocation_id}}
    )
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "discards the credit allocation and returns it" do
    expect(execution["data"]["destroyContractWalletCreditAllocation"]).to eq(
      "id" => credit_allocation.id,
      "walletId" => contract_wallet.id,
      "code" => "monthly_credits"
    )
    expect(CatalogWalletCreditAllocation.with_discarded.find(credit_allocation.id)).to be_discarded
  end

  context "when the mutation runs a second time" do
    before { destroy_credit_allocation }

    it "returns a not found error" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
    end
  end

  context "when the contract has ended" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it "returns contract_not_live and keeps the credit allocation" do
      expect_forbidden_code("contract_not_live")
      expect(credit_allocation.reload).to be_kept
    end
  end

  context "when the wallet has ended" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
    end

    it "returns wallet_terminated and keeps the credit allocation" do
      expect_forbidden_code("wallet_terminated")
      expect(credit_allocation.reload).to be_kept
    end
  end

  context "when the credit allocation belongs to another organization" do
    let(:credit_allocation_id) { create(:catalog_wallet_credit_allocation).id }

    it "returns a not found error and keeps it" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
      expect(CatalogWalletCreditAllocation.find(credit_allocation_id)).to be_kept
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error and keeps the credit allocation" do
      expect_forbidden_code("feature_unavailable")
      expect(credit_allocation.reload).to be_kept
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
    end
  end
end
