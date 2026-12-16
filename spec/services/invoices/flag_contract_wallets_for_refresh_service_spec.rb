# frozen_string_literal: true

require "rails_helper"

describe Invoices::FlagContractWalletsForRefreshService do
  subject(:result) { described_class.call(invoice:) }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, :draft, organization:, customer:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contracts) { [contract] }

  before do
    contracts.each do |billed_contract|
      contract_rate_card = create(:contract_rate_card, organization:, contract: billed_contract)
      rate_card_rate = create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
      create(:product_fee, invoice:, contract: billed_contract, contract_rate_card:, rate_card_rate:, organization:)
      create(:catalog_wallet, organization:, customer:, contract: billed_contract)
    end
  end

  it "flags the invoice's contracts for the clock without enqueueing a refresh" do
    expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

    expect(result).to be_success
    expect(contract.reload.awaiting_wallet_refresh).to be(true)
  end

  it "flags the contracts once the transaction commits" do
    ApplicationRecord.transaction do
      result

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end

    expect(contract.reload.awaiting_wallet_refresh).to be(true)
  end

  context "when the invoice bills several contracts" do
    let(:other_contract) { create(:contract, organization:, customer:) }
    let(:contracts) { [contract, other_contract] }

    it "flags them all" do
      result

      expect([contract, other_contract].map { it.reload.awaiting_wallet_refresh }).to eq([true, true])
    end
  end

  context "when the contract has no fee left on the invoice" do
    let(:contracts) { [] }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
    let(:operation) { create(:billing_operation, organization:, contract_rate_card:, invoice: operation_invoice) }
    let(:operation_invoice) { invoice }

    before do
      create(:catalog_wallet, organization:, customer:, contract:)
      operation
    end

    it "flags the contract of the billing operation" do
      result

      expect(contract.reload.awaiting_wallet_refresh).to be(true)
    end

    context "when the rate card was removed since" do
      before { contract_rate_card.discard! }

      it "flags the contract" do
        result

        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    context "when the operation is linked after the call" do
      let(:operation_invoice) { nil }

      it "flags the contract once the transaction commits" do
        ApplicationRecord.transaction do
          result
          operation.update!(invoice:)
        end

        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    context "when the operation belongs to another invoice" do
      let(:operation_invoice) { create(:invoice, :draft, organization:, customer:) }

      it "does not flag the contract" do
        result

        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end
  end

  context "when catalog wallets are disabled" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

    it "flags nothing" do
      expect(result).to be_success
      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end
end
