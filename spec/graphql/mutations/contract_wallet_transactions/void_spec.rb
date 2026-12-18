# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWalletTransactions::Void do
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

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: 7_500) }
  let(:wallet_transaction) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000,
      remaining_credit_amount_cents: 7_500)
  end
  let(:entry_id) { wallet_transaction.id }
  let(:input) { {id: entry_id, externalId: "void-42", creditAmount: "25"} }
  let(:mutation) do
    <<~GQL
      mutation($input: VoidContractWalletTransactionInput!) {
        voidContractWalletTransaction(input: $input) {
          id externalId walletId direction status reason creditAmountCents creditAmount
        }
      }
    GQL
  end

  before { wallet_transaction }

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def expect_validation_error(field, code)
    expect(execution["errors"].first["extensions"]).to eq(
      "status" => 422, "code" => "unprocessable_entity", "details" => {field => [code]}
    )
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "returns a settled outbound void entry and lowers the source's remaining credit" do
    void = execution["data"]["voidContractWalletTransaction"]

    expect(void).to eq(
      "id" => contract_wallet.transactions.outbound.sole.id,
      "externalId" => "void-42",
      "walletId" => contract_wallet.id,
      "direction" => "outbound",
      "status" => "settled",
      "reason" => "void",
      "creditAmountCents" => "2500", # 25 credits * 100
      "creditAmount" => "25.00"
    )
    expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500 - 2_500)
    expect(contract_wallet.reload.balance_cents).to eq(7_500 - 2_500)
  end

  context "without a credit amount" do
    let(:input) { {id: entry_id, externalId: "void-42"} }

    it "voids the whole remainder" do
      expect(execution["data"]["voidContractWalletTransaction"]).to include("creditAmountCents" => "7500", "creditAmount" => "75.00")
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(0)
    end

    context "when the entry has nothing left" do
      let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD") }
      let(:wallet_transaction) do
        create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000,
          remaining_credit_amount_cents: 0)
      end

      it "returns wallet_transaction_empty and writes nothing" do
        expect { execution }.not_to change(CatalogWalletTransaction, :count)

        expect_forbidden_code("wallet_transaction_empty")
      end
    end
  end

  context "when the credit amount is an explicit null" do
    let(:input) { super().merge(creditAmount: nil) }

    it "returns value_is_mandatory on creditAmount and leaves the entry alone" do
      expect_validation_error("creditAmount", "value_is_mandatory")
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end

  context "with more than the entry has left" do
    let(:input) { super().merge(creditAmount: "75.01") }

    it "returns exceeds_remaining_credit on creditAmount and leaves the entry alone" do
      expect_validation_error("creditAmount", "exceeds_remaining_credit")
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end

  context "with an outbound entry" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 2_500)
    end

    it "returns wallet_transaction_not_spendable" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_forbidden_code("wallet_transaction_not_spendable")
    end
  end

  context "with a pending entry" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000,
        remaining_credit_amount_cents: 0)
    end

    it "returns wallet_transaction_not_spendable" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_forbidden_code("wallet_transaction_not_spendable")
    end
  end

  context "with a terminated wallet" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: 7_500, terminated_at: Time.current)
    end

    it "returns wallet_terminated and leaves the entry alone" do
      expect_forbidden_code("wallet_terminated")
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end

  context "when the entry does not exist" do
    let(:entry_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {walletTransaction: ["not_found"]})
    end
  end

  context "when the entry belongs to another organization" do
    let(:other_entry) { create(:catalog_wallet_transaction, remaining_credit_amount_cents: 7_500) }
    let(:entry_id) { other_entry.id }

    it "returns a not found error and leaves the entry alone" do
      expect_not_found(execution, details: {walletTransaction: ["not_found"]})
      expect(other_entry.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end

  context "when the entry is recorded in this organization on a wallet of another one" do
    let(:other_entry) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: create(:catalog_wallet), remaining_credit_amount_cents: 7_500)
    end
    let(:entry_id) { other_entry.id }

    it "returns a not found error and leaves the entry alone" do
      expect_not_found(execution, details: {walletTransaction: ["not_found"]})
      expect(other_entry.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end

  context "when the wallet is deleted" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: 7_500, deleted_at: Time.current)
    end

    it "returns a not found error and leaves the entry alone" do
      expect_not_found(execution, details: {walletTransaction: ["not_found"]})
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error and leaves the entry alone" do
      expect_forbidden_code("feature_unavailable")
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error and leaves the entry alone" do
      expect_forbidden_code("feature_unavailable")
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
    end
  end
end
