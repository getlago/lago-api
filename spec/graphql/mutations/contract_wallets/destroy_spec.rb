# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::Destroy do
  subject(:execution) { destroy_contract_wallet }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits") }
  let(:contract_wallet_id) { contract_wallet.id }
  let(:mutation) do
    <<~GQL
      mutation($input: DestroyContractWalletInput!) {
        destroyContractWallet(input: $input) { id code balanceCents }
      }
    GQL
  end

  def destroy_contract_wallet
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {id: contract_wallet_id}}
    )
  end

  def list_contract_wallets
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: "contracts:view",
      query: "query($contractId: ID!) { contractWallets(contractId: $contractId) { collection { id } metadata { totalCount } } }",
      variables: {contractId: contract.id}
    )
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "returns the wallet, which is no longer listed" do
    expect(execution["data"]["destroyContractWallet"]).to eq("id" => contract_wallet.id, "code" => "ai_credits", "balanceCents" => "0")
    expect(contract_wallet.reload).to be_discarded
    expect(list_contract_wallets["data"]["contractWallets"]).to eq("collection" => [], "metadata" => {"totalCount" => 0})
  end

  context "with alerts" do
    let(:alert) { create(:catalog_wallet_alert, organization:, catalog_wallet: contract_wallet) }

    before { alert }

    it "deletes the alerts" do
      expect(execution["errors"]).to be_nil
      expect(UsageMonitoring::CatalogWalletAlert.where(id: alert.id)).not_to exist
    end
  end

  context "when the wallet holds a positive balance" do
    let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, balance_cents: 43_000) }

    it "returns wallet_holds_credit and keeps the wallet" do
      expect_forbidden_code("wallet_holds_credit")
      expect(contract_wallet.reload).to be_kept
    end
  end

  context "when the wallet has an unsettled inbound entry" do
    before { create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: contract_wallet) }

    it "returns wallet_holds_credit and keeps the wallet" do
      expect_forbidden_code("wallet_holds_credit")
      expect(contract_wallet.reload).to be_kept
    end
  end

  context "when the wallet has a credit allocation" do
    before { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet) }

    it "returns wallet_has_credit_allocations and keeps the wallet" do
      expect_forbidden_code("wallet_has_credit_allocations")
      expect(contract_wallet.reload).to be_kept
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "returns contract_not_live and keeps the wallet" do
        expect_forbidden_code("contract_not_live")
        expect(contract_wallet.reload).to be_kept
      end
    end
  end

  context "when the mutation runs a second time" do
    before { destroy_contract_wallet }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:contract_wallet_id) { create(:catalog_wallet).id }

    it "returns a not found error and keeps it" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
      expect(CatalogWallet.find(contract_wallet_id)).to be_kept
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
      expect(contract_wallet.reload).to be_kept
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
      expect(contract_wallet.reload).to be_kept
    end
  end
end
