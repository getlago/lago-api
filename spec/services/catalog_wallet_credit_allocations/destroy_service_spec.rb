# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocations::DestroyService do
  subject(:result) { described_class.call(credit_allocation:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD") }
  let(:credit_allocation) do
    create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:, code: "top_up", deleted_at:)
  end
  let(:deleted_at) { nil }

  before { allow(Utils::ActivityLog).to receive(:produce).and_call_original }

  it "soft deletes the credit allocation" do
    expect(result).to be_success
    expect(result.credit_allocation).to eq(credit_allocation)
    expect(result.credit_allocation).to be_discarded
    expect(CatalogWalletCreditAllocation.with_discarded.find(credit_allocation.id).deleted_at).to be_present
    expect(catalog_wallet.credit_allocations.reload).to be_empty
  end

  it "logs the deletion" do
    result

    expect(Utils::ActivityLog).to have_received(:produce)
      .with(credit_allocation, "contract_wallet_credit_allocation.deleted", after_commit: true)
  end

  it "locks the contract, the wallet and the credit allocation" do
    statements = capture_sql { result }

    expect(statements).to include(
      a_string_matching(/FROM "contracts".*FOR SHARE/),
      a_string_matching(/FROM "catalog_wallets".*FOR NO KEY UPDATE/),
      a_string_matching(/FROM "catalog_wallet_credit_allocations".*FOR UPDATE/)
    )
  end

  context "when the credit allocation granted credit" do
    let(:grant) do
      create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet:, credit_allocation:)
    end

    before { grant }

    it "keeps the grant entry linked to the deleted credit allocation" do
      expect(result).to be_success
      expect(grant.reload.credit_allocation_id).to eq(credit_allocation.id)
      expect(CatalogWalletTransaction.find(grant.id).credit_allocation).to eq(credit_allocation)
      expect(CatalogWalletTransaction.find(grant.id).credit_allocation).to be_discarded
    end
  end

  context "when a new credit allocation takes the code of the deleted one" do
    let(:new_allocation) do
      CatalogWalletCreditAllocations::CreateService.call(
        catalog_wallet:,
        params: {
          code: "top_up",
          trigger: "ongoing_balance",
          credit_amount: "50",
          threshold_credits: "0",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          priority: 1
        }
      )
    end

    it "creates it" do
      expect(result).to be_success
      expect(new_allocation).to be_success
      expect(new_allocation.credit_allocation.code).to eq("top_up")
      expect(new_allocation.credit_allocation.id).not_to eq(credit_allocation.id)
    end
  end

  context "when the credit allocation is the only one of the wallet" do
    let(:wallet_destroy) { ContractWallets::DestroyService.call(contract_wallet: CatalogWallet.find(catalog_wallet.id)) }

    before { credit_allocation }

    it "lets the wallet be deleted" do
      expect(ContractWallets::DestroyService.call(contract_wallet: CatalogWallet.find(catalog_wallet.id)).error.code)
        .to eq("wallet_has_credit_allocations")

      expect(result).to be_success
      expect(wallet_destroy).to be_success
      expect(wallet_destroy.contract_wallet).to be_discarded
    end
  end

  context "when the credit allocation was deleted before the lock" do
    before { CatalogWalletCreditAllocation.find(credit_allocation.id).discard! }

    it "fails and logs nothing" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("credit_allocation_not_found")
      expect(Utils::ActivityLog).not_to have_received(:produce)
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "refuses the write and keeps the credit allocation" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("contract_not_live")
        expect(credit_allocation.reload).to be_kept
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end
  end

  context "when the wallet has ended" do
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", terminated_at: Time.current) }

    it "refuses the write and keeps the credit allocation" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("wallet_terminated")
      expect(credit_allocation.reload).to be_kept
    end
  end

  context "when the wallet was deleted before the lock" do
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", deleted_at: Time.current) }

    it "fails and keeps the credit allocation" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("contract_wallet_not_found")
      expect(credit_allocation.reload).to be_kept
    end
  end

  context "without a credit allocation" do
    let(:credit_allocation) { nil }

    it "fails" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("credit_allocation_not_found")
    end
  end
end
