# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractWalletConsumptionsResolver do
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
  let_it_be(:top_up) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet) }
  let_it_be(:other_top_up) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet) }
  let_it_be(:invoice_application) do
    create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet,
      invoice: create(:invoice, organization:, customer:))
  end
  let_it_be(:other_invoice_application) do
    create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet,
      invoice: create(:invoice, organization:, customer:))
  end
  let_it_be(:void) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, direction: "outbound", reason: "void",
      purchase_amount_cents: nil, remaining_credit_amount_cents: nil)
  end

  # The rows of spec/requests/api/v2/contract_wallets/consumptions_controller_spec.rb, plus a second funding of the invoice
  # application and a payment of another invoice.
  let_it_be(:fee_paid) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: invoice_application,
      credit_amount_cents: 3_025, created_at: Time.zone.parse("2026-10-03 10:00:00"))
  end
  let_it_be(:voided) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: void, fee: nil,
      credit_amount_cents: 1_000, created_at: Time.zone.parse("2026-10-02 10:00:00"))
  end
  let_it_be(:second_funding) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: other_top_up, outbound_transaction: invoice_application,
      credit_amount_cents: 500, created_at: Time.zone.parse("2026-10-01 10:00:00"))
  end
  let_it_be(:other_invoice_paid) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: other_invoice_application,
      credit_amount_cents: 200, created_at: Time.zone.parse("2026-09-30 10:00:00"))
  end

  let(:required_permission) { "contracts:view" }
  let(:contract_wallet_id) { contract_wallet.id }
  let(:page) { nil }
  let(:limit) { nil }
  let(:filters) { {} }
  let(:query) do
    <<~GQL
      query($contractWalletId: ID!, $walletTransactionId: ID, $invoiceId: ID, $page: Int, $limit: Int) {
        contractWalletConsumptions(
          contractWalletId: $contractWalletId, walletTransactionId: $walletTransactionId, invoiceId: $invoiceId, page: $page, limit: $limit
        ) {
          collection {
            id walletId inboundTransaction { id } outboundTransaction { id } feeId invoiceId currency
            creditAmountCents creditAmount createdAt
          }
          metadata { currentPage totalCount }
        }
      }
    GQL
  end

  def collection_ids
    execution["data"]["contractWalletConsumptions"]["collection"].pluck("id")
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  before_all do
    # A consumption of another wallet of the same contract is not listed.
    create(:catalog_wallet_consumption, organization:,
      inbound_transaction: create(:catalog_wallet_transaction, organization:,
        catalog_wallet: create(:catalog_wallet, organization:, customer:, contract:)))
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the consumptions of the wallet, newest first" do
    response = execution["data"]["contractWalletConsumptions"]

    expect(response["collection"]).to eq([
      {
        "id" => fee_paid.id,
        "walletId" => contract_wallet.id,
        "inboundTransaction" => {"id" => top_up.id},
        "outboundTransaction" => {"id" => invoice_application.id},
        "feeId" => fee_paid.fee_id,
        "invoiceId" => invoice_application.invoice_id,
        "currency" => "USD",
        "creditAmountCents" => "3025",
        "creditAmount" => "30.25", # 3_025 cents in USD
        "createdAt" => "2026-10-03T10:00:00Z"
      },
      {
        "id" => voided.id,
        "walletId" => contract_wallet.id,
        "inboundTransaction" => {"id" => top_up.id},
        "outboundTransaction" => {"id" => void.id},
        "feeId" => nil,
        "invoiceId" => nil,
        "currency" => "USD",
        "creditAmountCents" => "1000",
        "creditAmount" => "10.00", # 1_000 cents in USD
        "createdAt" => "2026-10-02T10:00:00Z"
      },
      {
        "id" => second_funding.id,
        "walletId" => contract_wallet.id,
        "inboundTransaction" => {"id" => other_top_up.id},
        "outboundTransaction" => {"id" => invoice_application.id},
        "feeId" => second_funding.fee_id,
        "invoiceId" => invoice_application.invoice_id,
        "currency" => "USD",
        "creditAmountCents" => "500",
        "creditAmount" => "5.00", # 500 cents in USD
        "createdAt" => "2026-10-01T10:00:00Z"
      },
      {
        "id" => other_invoice_paid.id,
        "walletId" => contract_wallet.id,
        "inboundTransaction" => {"id" => top_up.id},
        "outboundTransaction" => {"id" => other_invoice_application.id},
        "feeId" => other_invoice_paid.fee_id,
        "invoiceId" => other_invoice_application.invoice_id,
        "currency" => "USD",
        "creditAmountCents" => "200",
        "creditAmount" => "2.00", # 200 cents in USD
        "createdAt" => "2026-09-30T10:00:00Z"
      }
    ])
    expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 4)
  end

  it "does not trigger N+1 queries", :bullet do
    collection = execution["data"]["contractWalletConsumptions"]["collection"]

    expect(collection.map { [it["walletId"], it["inboundTransaction"]["id"], it["currency"]] }).to eq([
      [contract_wallet.id, top_up.id, "USD"],
      [contract_wallet.id, top_up.id, "USD"],
      [contract_wallet.id, other_top_up.id, "USD"],
      [contract_wallet.id, top_up.id, "USD"]
    ])
  end

  context "with pagination" do
    let(:page) { 2 }
    let(:limit) { 2 }

    it "returns the requested page" do
      response = execution["data"]["contractWalletConsumptions"]

      expect(response["collection"].pluck("id")).to eq([second_funding.id, other_invoice_paid.id])
      expect(response["metadata"]).to eq("currentPage" => 2, "totalCount" => 4)
    end
  end

  context "with consumptions created at the same time" do
    let_it_be(:tied_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let_it_be(:tied_consumptions) do
      tied_entry = create(:catalog_wallet_transaction, organization:, catalog_wallet: tied_wallet)
      create_list(:catalog_wallet_consumption, 2, organization:, inbound_transaction: tied_entry, created_at: 1.hour.ago.change(usec: 0))
    end

    let(:contract_wallet_id) { tied_wallet.id }

    it "orders them by id descending, as REST" do
      expect(collection_ids).to eq(tied_consumptions.map(&:id).sort.reverse)
    end
  end

  context "with an inbound entry as walletTransactionId" do
    let(:filters) { {walletTransactionId: top_up.id} }

    it "returns what the entry paid" do
      expect(collection_ids).to eq([fee_paid.id, voided.id, other_invoice_paid.id])
    end
  end

  context "with an outbound entry as walletTransactionId" do
    let(:filters) { {walletTransactionId: invoice_application.id} }

    it "returns what funded the entry" do
      expect(collection_ids).to eq([fee_paid.id, second_funding.id])
    end
  end

  context "with the invoiceId filter" do
    let(:filters) { {invoiceId: other_invoice_application.invoice_id} }

    it "returns the consumptions that paid the invoice" do
      expect(collection_ids).to eq([other_invoice_paid.id])
    end
  end

  context "when walletTransactionId is not a uuid" do
    let(:filters) { {walletTransactionId: "abc"} }

    it "returns a validation error, rather than ignoring the filter" do
      expect_unprocessable_entity(execution, details: {walletTransactionId: ["is in invalid format"]})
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
        create(:catalog_wallet_consumption, organization:,
          inbound_transaction: create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet))
      end
    end

    let(:contract_wallet_id) { deleted_wallet.id }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let_it_be(:foreign_consumption) { create(:catalog_wallet_consumption) }

    let(:contract_wallet_id) { foreign_consumption.inbound_transaction.catalog_wallet_id }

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
