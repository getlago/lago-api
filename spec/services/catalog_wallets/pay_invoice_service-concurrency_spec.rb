# frozen_string_literal: true

require "rails_helper"

RSpec.describe CatalogWallets::PayInvoiceService, transaction: false do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:, currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:invoice) { create(:invoice, organization:, customer:, currency: "EUR", total_amount_cents: 150) }
  let(:tax) { create(:tax, organization:) }
  let(:deletion) { start_before_commit { Taxes::DestroyService.call!(tax:) } }
  let(:wallet_ids) { Array.new(2) { SecureRandom.uuid }.sort }
  let(:first_stage) { "tax_on_consumption" }
  let(:first_wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, id: wallet_ids.last, priority: 10,
      tax_application: first_stage, balance_cents: 100)
  end
  let(:second_wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, id: wallet_ids.first, priority: 20,
      tax_application: "tax_on_consumption", balance_cents: 100)
  end

  before do
    card = create(:contract_rate_card, organization:, contract:)
    create(:product_fee, invoice:, contract:, contract_rate_card: card, amount_cents: 150, precise_amount_cents: 150,
      properties: {"from_datetime" => "2026-03-01T00:00:00Z"})
    [first_wallet, second_wallet].each do |wallet|
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 100)
      create(:catalog_wallet_applied_tax, organization:, tax:, catalog_wallet: wallet)
    end

    allow(CatalogWallets::Ledger::DebitService).to receive(:call!).and_wrap_original do |debit, **args|
      debit.call(**args).tap { deletion if args[:wallet] == first_wallet }
    end
  end

  shared_examples "a payment during tax deletion" do
    it "spends in priority order while tax deletion locks the same wallets in ID order" do
      ApplicationRecord.transaction do
        [first_stage, "tax_on_consumption"].uniq.each do |stage|
          described_class.call!(invoice:, tax_application: stage)
        end
      end

      expect(Timeout.timeout(10) { deletion.value }).to be_success
      expect(first_wallet.reload.balance_cents).to eq(0)
      expect(second_wallet.reload.balance_cents).to eq(50)
      expect(tax.reload).to be_discarded
    end
  end

  include_examples "a payment during tax deletion"

  context "when the first wallet pays before tax" do
    let(:first_stage) { "tax_on_purchase" }
    let(:empty_wallet) { create(:catalog_wallet, organization:, customer:, contract:, tax_application: "tax_on_consumption") }
    let(:exhausted_wallet) { create(:catalog_wallet, organization:, customer:, contract:, tax_application: "tax_on_consumption") }

    it "locks only after-tax wallets with spendable entries" do
      empty_wallet
      create(:catalog_wallet_transaction, organization:, catalog_wallet: exhausted_wallet, remaining_credit_amount_cents: 0)

      ApplicationRecord.transaction do
        described_class.call!(invoice:, tax_application: first_stage)
        available = Thread.new do
          ApplicationRecord.connection_pool.with_connection do
            contract.wallets.lock("FOR UPDATE SKIP LOCKED").pluck(:id)
          end
        end.value

        expect(available).to contain_exactly(empty_wallet.id, exhausted_wallet.id)
      end

      expect(Timeout.timeout(10) { deletion.value }).to be_success
    end

    include_examples "a payment during tax deletion"
  end
end
