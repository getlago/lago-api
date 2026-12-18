# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractWalletTransactionResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {id: wallet_transaction_id}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD") }
  let_it_be(:wallet_transaction) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, purchase_amount_cents: 5_000,
      credit_amount_cents: 10_000, remaining_credit_amount_cents: 7_500, priority: 10, external_id: "top-up-42")
  end

  let(:required_permission) { "contracts:view" }
  let(:wallet_transaction_id) { wallet_transaction.id }
  let(:query) do
    <<~GQL
      query($id: ID!) {
        contractWalletTransaction(id: $id) {
          id externalId walletId direction status reason currency
          purchaseAmountCents creditAmountCents creditAmount remainingCreditAmountCents remainingCreditAmount priority
          wallet { id code }
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the entry" do
    expect(execution["data"]["contractWalletTransaction"]).to eq(
      "id" => wallet_transaction.id,
      "externalId" => "top-up-42",
      "walletId" => contract_wallet.id,
      "direction" => "inbound",
      "status" => "settled",
      "reason" => "top_up",
      "currency" => "USD",
      "purchaseAmountCents" => "5000",
      "creditAmountCents" => "10000",
      "creditAmount" => "100.00", # 10_000 cents in USD
      "remainingCreditAmountCents" => "7500",
      "remainingCreditAmount" => "75.00", # 7_500 cents in USD
      "priority" => 10,
      "wallet" => {"id" => contract_wallet.id, "code" => "ai_credits"}
    )
  end

  context "when the entry does not exist" do
    let(:wallet_transaction_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {walletTransaction: ["not_found"]})
    end
  end

  context "when the entry belongs to another organization" do
    let_it_be(:foreign_entry) { create(:catalog_wallet_transaction) }

    let(:wallet_transaction_id) { foreign_entry.id }

    it "returns a not found error" do
      expect_not_found(execution, details: {walletTransaction: ["not_found"]})
    end
  end

  context "when the entry belongs to a deleted wallet" do
    let_it_be(:deleted_wallet_entry) do
      deleted_wallet = create(:catalog_wallet, organization:, customer:, contract:, deleted_at: Time.current)
      create(:catalog_wallet_transaction, organization:, catalog_wallet: deleted_wallet)
    end

    let(:wallet_transaction_id) { deleted_wallet_entry.id }

    it "returns a not found error" do
      expect_not_found(execution, details: {walletTransaction: ["not_found"]})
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
