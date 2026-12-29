# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractWalletTransactionsResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {contractWalletId: contract_wallet_id, page:, limit:, **filters}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD") }
  let_it_be(:credit_allocation) do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "monthly_allowance")
  end
  let_it_be(:removed_allocation) do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "legacy_allowance",
      deleted_at: Time.current)
  end
  let_it_be(:invoice) { create(:invoice, organization:, customer:, currency: "USD", number: "ACME-001") }
  let_it_be(:payment) { create(:payment, organization:, payable: invoice) }

  # The REST entries of spec/requests/api/v2/contract_wallets/transactions_controller_spec.rb, plus a removed allocation's grant.
  let_it_be(:top_up) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, purchase_amount_cents: 5_000,
      credit_amount_cents: 10_000, remaining_credit_amount_cents: 7_500, priority: 10, external_id: "top-up-42",
      created_at: Time.zone.parse("2026-10-03 10:00:00"))
  end
  let_it_be(:pending_top_up) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: contract_wallet,
      created_at: Time.zone.parse("2026-10-02 10:00:00"))
  end
  let_it_be(:grant) do
    create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet, credit_allocation:,
      created_at: Time.zone.parse("2026-10-01 10:00:00"))
  end
  let_it_be(:invoice_application) do
    create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet, invoice:, priority: 10,
      created_at: Time.zone.parse("2026-09-30 10:00:00"))
  end
  let_it_be(:removed_allocation_grant) do
    create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet,
      credit_allocation: removed_allocation, created_at: Time.zone.parse("2026-09-29 10:00:00"))
  end

  let(:required_permission) { "contracts:view" }
  let(:contract_wallet_id) { contract_wallet.id }
  let(:page) { nil }
  let(:limit) { nil }
  let(:filters) { {} }
  let(:query) do
    <<~GQL
      query(
        $contractWalletId: ID!, $page: Int, $limit: Int,
        $direction: ContractWalletTransactionDirectionEnum, $status: ContractWalletTransactionStatusEnum,
        $reason: ContractWalletTransactionReasonEnum, $creditAllocationCode: String,
        $createdAtFrom: ISO8601DateTime, $createdAtTo: ISO8601DateTime, $searchTerm: String
      ) {
        contractWalletTransactions(
          contractWalletId: $contractWalletId, page: $page, limit: $limit,
          direction: $direction, status: $status, reason: $reason, creditAllocationCode: $creditAllocationCode,
          createdAtFrom: $createdAtFrom, createdAtTo: $createdAtTo, searchTerm: $searchTerm
        ) {
          collection {
            id externalId walletId creditAllocationId creditAllocationCode direction status reason allocationType currency
            purchaseAmountCents creditAmountCents creditAmount remainingCreditAmountCents remainingCreditAmount priority
            invoice { id number payments { id } }
            metadata { key value }
            settledAt failedAt createdAt updatedAt
          }
          metadata { currentPage totalCount }
        }
      }
    GQL
  end

  def collection_ids
    execution["data"]["contractWalletTransactions"]["collection"].pluck("id")
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def iso8601(time)
    time&.iso8601
  end

  before_all do
    create(:item_metadata, organization:, owner: top_up, value: {"source" => "dashboard"})

    # An entry of another wallet of the same contract is not listed.
    create(:catalog_wallet_transaction, organization:, catalog_wallet: create(:catalog_wallet, organization:, customer:, contract:))
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the entries of the wallet, newest first" do
    response = execution["data"]["contractWalletTransactions"]

    expect(response["collection"]).to eq([
      {
        "id" => top_up.id,
        "externalId" => "top-up-42",
        "walletId" => contract_wallet.id,
        "creditAllocationId" => nil,
        "creditAllocationCode" => nil,
        "direction" => "inbound",
        "status" => "settled",
        "reason" => "top_up",
        "allocationType" => nil,
        "currency" => "USD",
        "purchaseAmountCents" => "5000",
        "creditAmountCents" => "10000",
        "creditAmount" => "100.00", # 10_000 cents in USD
        "remainingCreditAmountCents" => "7500",
        "remainingCreditAmount" => "75.00", # 7_500 cents in USD
        "priority" => 10,
        "invoice" => nil,
        "metadata" => [{"key" => "source", "value" => "dashboard"}],
        "settledAt" => iso8601(top_up.settled_at),
        "failedAt" => nil,
        "createdAt" => "2026-10-03T10:00:00Z",
        "updatedAt" => iso8601(top_up.updated_at)
      },
      {
        "id" => pending_top_up.id,
        "externalId" => nil,
        "walletId" => contract_wallet.id,
        "creditAllocationId" => nil,
        "creditAllocationCode" => nil,
        "direction" => "inbound",
        "status" => "pending",
        "reason" => "top_up",
        "allocationType" => nil,
        "currency" => "USD",
        "purchaseAmountCents" => "0",
        "creditAmountCents" => "10000",
        "creditAmount" => "100.00",
        "remainingCreditAmountCents" => "10000",
        "remainingCreditAmount" => "100.00",
        "priority" => pending_top_up.priority,
        "invoice" => nil,
        "metadata" => nil,
        "settledAt" => nil,
        "failedAt" => nil,
        "createdAt" => "2026-10-02T10:00:00Z",
        "updatedAt" => iso8601(pending_top_up.updated_at)
      },
      {
        "id" => grant.id,
        "externalId" => nil,
        "walletId" => contract_wallet.id,
        "creditAllocationId" => credit_allocation.id,
        "creditAllocationCode" => "monthly_allowance",
        "direction" => "inbound",
        "status" => "settled",
        "reason" => "credit_allocation",
        "allocationType" => "billing_cycle",
        "currency" => "USD",
        "purchaseAmountCents" => "0",
        "creditAmountCents" => "10000",
        "creditAmount" => "100.00",
        "remainingCreditAmountCents" => "10000",
        "remainingCreditAmount" => "100.00",
        "priority" => grant.priority,
        "invoice" => nil,
        "metadata" => nil,
        "settledAt" => iso8601(grant.settled_at),
        "failedAt" => nil,
        "createdAt" => "2026-10-01T10:00:00Z",
        "updatedAt" => iso8601(grant.updated_at)
      },
      {
        "id" => invoice_application.id,
        "externalId" => nil,
        "walletId" => contract_wallet.id,
        "creditAllocationId" => nil,
        "creditAllocationCode" => nil,
        "direction" => "outbound",
        "status" => "settled",
        "reason" => "invoice_application",
        "allocationType" => nil,
        "currency" => "USD",
        "purchaseAmountCents" => nil,
        "creditAmountCents" => "10000",
        "creditAmount" => "100.00",
        "remainingCreditAmountCents" => nil,
        "remainingCreditAmount" => nil,
        # Stored as 10, but an outbound entry has no spending priority.
        "priority" => nil,
        "invoice" => {"id" => invoice.id, "number" => "ACME-001", "payments" => [{"id" => payment.id}]},
        "metadata" => nil,
        "settledAt" => iso8601(invoice_application.settled_at),
        "failedAt" => nil,
        "createdAt" => "2026-09-30T10:00:00Z",
        "updatedAt" => iso8601(invoice_application.updated_at)
      },
      {
        "id" => removed_allocation_grant.id,
        "externalId" => nil,
        "walletId" => contract_wallet.id,
        "creditAllocationId" => removed_allocation.id,
        "creditAllocationCode" => "legacy_allowance",
        "direction" => "inbound",
        "status" => "settled",
        "reason" => "credit_allocation",
        "allocationType" => "billing_cycle",
        "currency" => "USD",
        "purchaseAmountCents" => "0",
        "creditAmountCents" => "10000",
        "creditAmount" => "100.00",
        "remainingCreditAmountCents" => "10000",
        "remainingCreditAmount" => "100.00",
        "priority" => removed_allocation_grant.priority,
        "invoice" => nil,
        "metadata" => nil,
        "settledAt" => iso8601(removed_allocation_grant.settled_at),
        "failedAt" => nil,
        "createdAt" => "2026-09-29T10:00:00Z",
        "updatedAt" => iso8601(removed_allocation_grant.updated_at)
      }
    ])
    expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 5)
  end

  it "does not trigger N+1 queries", :bullet do
    collection = execution["data"]["contractWalletTransactions"]["collection"]

    expect(collection.map { [it["creditAllocationCode"], it["invoice"]&.dig("number"), it["metadata"]&.size] }).to eq([
      [nil, nil, 1],
      [nil, nil, nil],
      ["monthly_allowance", nil, nil],
      [nil, "ACME-001", nil],
      ["legacy_allowance", nil, nil]
    ])
  end

  context "with pagination" do
    let(:page) { 2 }
    let(:limit) { 2 }

    it "returns the requested page" do
      response = execution["data"]["contractWalletTransactions"]

      expect(response["collection"].pluck("id")).to eq([grant.id, invoice_application.id])
      expect(response["metadata"]).to eq("currentPage" => 2, "totalCount" => 5)
    end
  end

  context "with entries created at the same time" do
    let_it_be(:tied_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let_it_be(:tied_entries) do
      create_list(:catalog_wallet_transaction, 2, organization:, catalog_wallet: tied_wallet, created_at: 1.hour.ago.change(usec: 0))
    end

    let(:contract_wallet_id) { tied_wallet.id }

    it "orders them by id descending, as REST" do
      expect(collection_ids).to eq(tied_entries.map(&:id).sort.reverse)
    end
  end

  context "with the direction filter" do
    let(:filters) { {direction: "outbound"} }

    it "returns the entries in that direction" do
      expect(collection_ids).to eq([invoice_application.id])
    end
  end

  context "with the status filter" do
    let(:filters) { {status: "pending"} }

    it "returns the entries in that status" do
      expect(collection_ids).to eq([pending_top_up.id])
    end
  end

  context "with the reason filter" do
    let(:filters) { {reason: "top_up"} }

    it "returns the entries with that reason" do
      expect(collection_ids).to eq([top_up.id, pending_top_up.id])
    end
  end

  context "with the creditAllocationCode filter" do
    let(:filters) { {creditAllocationCode: "monthly_allowance"} }

    it "returns the entries that credit allocation created" do
      expect(collection_ids).to eq([grant.id])
    end
  end

  context "with the code of a removed credit allocation" do
    let(:filters) { {creditAllocationCode: "legacy_allowance"} }

    it "returns the entries it created before its removal" do
      expect(collection_ids).to eq([removed_allocation_grant.id])
    end
  end

  context "with the createdAtFrom filter" do
    let(:filters) { {createdAtFrom: "2026-10-02T10:00:00Z"} }

    it "returns the entries created from that time, included" do
      expect(collection_ids).to eq([top_up.id, pending_top_up.id])
    end
  end

  context "with the createdAtTo filter" do
    let(:filters) { {createdAtTo: "2026-09-30T10:00:00Z"} }

    it "returns the entries created until that time, included" do
      expect(collection_ids).to eq([invoice_application.id, removed_allocation_grant.id])
    end
  end

  context "with a search term" do
    let(:filters) { {searchTerm: "top-up"} }

    it "returns only the entries it matches" do
      response = execution["data"]["contractWalletTransactions"]

      expect(response["collection"].pluck("id")).to eq([top_up.id])
      expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 1)
    end
  end

  context "with several filters" do
    let(:filters) { {direction: "inbound", status: "settled", reason: "credit_allocation", createdAtFrom: "2026-09-30T00:00:00Z"} }

    it "returns the entries matching all of them" do
      expect(collection_ids).to eq([grant.id])
    end
  end

  context "when the query refuses the filters" do
    before do
      failed_result = ContractWalletTransactionsQuery::Result.new.single_validation_failure!(field: :status, error_code: "value_is_invalid")
      allow(ContractWalletTransactionsQuery).to receive(:call).and_return(failed_result)
    end

    it "returns the validation error" do
      expect_unprocessable_entity(execution, details: {status: ["value_is_invalid"]})
    end
  end

  context "when the wallet does not exist" do
    let(:contract_wallet_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let_it_be(:deleted_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, deleted_at: Time.current).tap do |wallet|
        create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet)
      end
    end

    let(:contract_wallet_id) { deleted_wallet.id }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let_it_be(:foreign_entry) { create(:catalog_wallet_transaction) }

    let(:contract_wallet_id) { foreign_entry.catalog_wallet_id }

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
