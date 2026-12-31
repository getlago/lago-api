# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ContractWalletTransactions::Object do
  subject { described_class }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, currency: "USD") }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD") }
  let(:wallet_transaction) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000,
      remaining_credit_amount_cents: 7_500, purchase_amount_cents: 5_000, priority: 10, external_id: "top-up-42",
      invoice_requires_successful_payment: true)
  end

  it "has the expected fields with correct types" do
    expect(subject.graphql_name).to eq("ContractWalletTransaction")
    expect(subject.fields.keys).to match_array(
      %w[
        id externalId walletId wallet creditAllocationId creditAllocationCode creditAllocationDeletedAt direction status reason allocationType
        currency purchaseAmountCents invoiceRequiresSuccessfulPayment creditAmountCents creditAmount remainingCreditAmountCents remainingCreditAmount
        priority invoice metadata settledAt failedAt createdAt updatedAt
      ]
    )
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:external_id).of_type("String")
    expect(subject).to have_field(:wallet_id).of_type("ID!")
    expect(subject).to have_field(:wallet).of_type("ContractWallet!")
    expect(subject).to have_field(:credit_allocation_id).of_type("ID")
    expect(subject).to have_field(:credit_allocation_code).of_type("String")
    expect(subject).to have_field(:credit_allocation_deleted_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:direction).of_type("ContractWalletTransactionDirectionEnum!")
    expect(subject).to have_field(:status).of_type("ContractWalletTransactionStatusEnum!")
    expect(subject).to have_field(:reason).of_type("ContractWalletTransactionReasonEnum!")
    expect(subject).to have_field(:allocation_type).of_type("WalletCreditAllocationTriggerEnum")
    expect(subject).to have_field(:currency).of_type("CurrencyEnum!")
    expect(subject).to have_field(:purchase_amount_cents).of_type("BigInt")
    expect(subject).to have_field(:invoice_requires_successful_payment).of_type("Boolean")
    expect(subject).to have_field(:credit_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:credit_amount).of_type("String!")
    expect(subject).to have_field(:remaining_credit_amount_cents).of_type("BigInt")
    expect(subject).to have_field(:remaining_credit_amount).of_type("String")
    expect(subject).to have_field(:priority).of_type("Int")
    expect(subject).to have_field(:invoice).of_type("Invoice")
    expect(subject).to have_field(:metadata).of_type("[ItemMetadata!]")
    expect(subject).to have_field(:settled_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:failed_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:updated_at).of_type("ISO8601DateTime!")
  end

  describe "an inbound top-up entry" do
    it "resolves its wallet, amounts and priority" do
      expect(run_graphql_field("ContractWalletTransaction.externalId", wallet_transaction)).to eq("top-up-42")
      expect(run_graphql_field("ContractWalletTransaction.walletId", wallet_transaction)).to eq(contract_wallet.id)
      expect(run_graphql_field("ContractWalletTransaction.wallet", wallet_transaction)).to eq(contract_wallet)
      expect(run_graphql_field("ContractWalletTransaction.currency", wallet_transaction)).to eq("USD")
      expect(run_graphql_field("ContractWalletTransaction.creditAmount", wallet_transaction)).to eq("100.00") # 10_000 / 100
      expect(run_graphql_field("ContractWalletTransaction.remainingCreditAmount", wallet_transaction)).to eq("75.00") # 7_500 / 100
      expect(run_graphql_field("ContractWalletTransaction.priority", wallet_transaction)).to eq(10)
      expect(run_graphql_field("ContractWalletTransaction.invoiceRequiresSuccessfulPayment", wallet_transaction)).to be(true)
      expect(run_graphql_field("ContractWalletTransaction.creditAllocationCode", wallet_transaction)).to be_nil
      expect(run_graphql_field("ContractWalletTransaction.creditAllocationDeletedAt", wallet_transaction)).to be_nil
      expect(run_graphql_field("ContractWalletTransaction.invoice", wallet_transaction)).to be_nil
      expect(run_graphql_field("ContractWalletTransaction.metadata", wallet_transaction)).to be_nil
    end
  end

  describe "a deleted wallet" do
    before { contract_wallet.discard! }

    it "still resolves" do
      expect(run_graphql_field("ContractWalletTransaction.wallet", CatalogWalletTransaction.find(wallet_transaction.id)))
        .to eq(contract_wallet)
    end
  end

  describe "an outbound invoice application" do
    let(:invoice) { create(:invoice, organization:, customer:, status: :finalized) }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet, invoice:, priority: 10)
    end

    it "has no priority, no remaining amount and no external id" do
      expect(run_graphql_field("ContractWalletTransaction.priority", wallet_transaction)).to be_nil
      expect(run_graphql_field("ContractWalletTransaction.remainingCreditAmountCents", wallet_transaction)).to be_nil
      expect(run_graphql_field("ContractWalletTransaction.remainingCreditAmount", wallet_transaction)).to be_nil
      expect(run_graphql_field("ContractWalletTransaction.externalId", wallet_transaction)).to be_nil
    end

    it "resolves its finalized invoice" do
      expect(run_graphql_field("ContractWalletTransaction.invoice", wallet_transaction)).to eq(invoice)
    end

    context "when the invoice is not visible" do
      let(:invoice) { create(:invoice, :open, organization:, customer:) }

      it "returns no invoice" do
        expect(run_graphql_field("ContractWalletTransaction.invoice", wallet_transaction)).to be_nil
      end
    end
  end

  describe "a credit allocation grant" do
    let(:allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "monthly") }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet, credit_allocation: allocation)
    end

    it "names its allocation" do
      expect(run_graphql_field("ContractWalletTransaction.creditAllocationId", wallet_transaction)).to eq(allocation.id)
      expect(run_graphql_field("ContractWalletTransaction.creditAllocationCode", wallet_transaction)).to eq("monthly")
      expect(run_graphql_field("ContractWalletTransaction.creditAllocationDeletedAt", wallet_transaction)).to be_nil
      expect(run_graphql_field("ContractWalletTransaction.allocationType", wallet_transaction)).to eq("billing_cycle")
      expect(run_graphql_field("ContractWalletTransaction.reason", wallet_transaction)).to eq("credit_allocation")
    end

    context "when the allocation was removed" do
      before { allocation.discard! }

      it "still names it" do
        expect(run_graphql_field("ContractWalletTransaction.creditAllocationCode", CatalogWalletTransaction.find(wallet_transaction.id)))
          .to eq("monthly")
      end

      it "returns when it was removed" do
        expect(run_graphql_field("ContractWalletTransaction.creditAllocationDeletedAt", CatalogWalletTransaction.find(wallet_transaction.id)))
          .to eq(allocation.reload.deleted_at)
      end
    end
  end

  describe "an entry with metadata" do
    before { create(:item_metadata, organization:, owner: wallet_transaction, value: {"source" => "dashboard"}) }

    it "returns its key-value pairs, which ItemMetadata renders as key and value" do
      expect(run_graphql_field("ContractWalletTransaction.metadata", wallet_transaction)).to eq({"source" => "dashboard"})
    end
  end
end
