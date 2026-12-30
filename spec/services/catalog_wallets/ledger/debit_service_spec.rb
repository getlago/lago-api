# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::Ledger::DebitService do
  subject(:result) { described_class.call(wallet:, reason:, consumptions:, invoice:, external_id:, request_digest:) }

  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:, updated_at: 1.day.ago) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, balance_cents: 15_000) }
  let(:older_entry) { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 5_000) }
  let(:newer_entry) { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 10_000) }
  let(:invoice) { create(:invoice, organization:, customer:) }
  let(:first_fee) { create(:fee, invoice:) }
  let(:second_fee) { create(:fee, invoice:) }
  let(:reason) { "invoice_application" }
  let(:external_id) { nil }
  let(:request_digest) { nil }
  let(:consumptions) do
    [
      {inbound_transaction: older_entry, fee: first_fee, credit_amount_cents: 5_000},
      {inbound_transaction: newer_entry, fee: first_fee, credit_amount_cents: 2_000},
      {inbound_transaction: newer_entry, fee: second_fee, credit_amount_cents: 3_000}
    ]
  end

  before { allow(CatalogWallets::ThresholdTopUpService).to receive(:call).and_call_original }

  def race(&block)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(&block)
    rescue => e
      e
    end
  end

  shared_examples "an outbound transaction webhook" do |remaining_balance|
    it "reports one outbound entry and one new wallet balance for all consumptions" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob)
        .with("contract_wallet_transaction.created", an_instance_of(CatalogWalletTransaction), anything)
      perform_enqueued_jobs(only: SendWebhookJob)

      expect(organization.webhooks.pluck(:webhook_type, :object_id)).to match_array([
        ["contract_wallet_transaction.created", result.wallet_transaction.id],
        ["contract_wallet.updated", wallet.id]
      ])
      updated = organization.webhooks.find_by!(webhook_type: "contract_wallet.updated")
      expect(updated.payload.dig("contract_wallet", "balance_cents")).to eq(remaining_balance)
    end
  end

  it_behaves_like "an outbound transaction webhook", 15_000 - 5_000 - 2_000 - 3_000

  it "writes one outbound entry for the total" do
    freeze_time do
      expect(result).to be_success
      expect(result.wallet_transaction).to have_attributes(
        organization_id: organization.id,
        catalog_wallet_id: wallet.id,
        direction: "outbound",
        status: "settled",
        settled_at: Time.current,
        reason: "invoice_application",
        invoice_id: invoice.id,
        credit_amount_cents: 5_000 + 2_000 + 3_000,
        purchase_amount_cents: nil,
        remaining_credit_amount_cents: nil
      )
      expect(result.replayed).to be(false)
    end
  end

  it "records which entry paid which fee" do
    rows = result.wallet_transaction.fundings.map { [it.inbound_transaction_id, it.fee_id, it.credit_amount_cents, it.organization_id] }

    expect(rows).to match_array([
      [older_entry.id, first_fee.id, 5_000, organization.id],
      [newer_entry.id, first_fee.id, 2_000, organization.id],
      [newer_entry.id, second_fee.id, 3_000, organization.id]
    ])
  end

  it "lowers the paying entries and the balance by the same total" do
    result

    expect(older_entry.reload.remaining_credit_amount_cents).to eq(5_000 - 5_000)
    expect(newer_entry.reload.remaining_credit_amount_cents).to eq(10_000 - 2_000 - 3_000)
    expect(wallet.reload).to have_attributes(balance_cents: 15_000 - 10_000, ongoing_balance_cents: 0)
    expect(wallet.balance_cents).to eq(wallet.transactions.inbound.settled.sum(:remaining_credit_amount_cents))
  end

  shared_examples "a debit that flags nothing" do
    it "neither flags the contract nor enqueues its refresh" do
      expect { result }
        .to not_have_enqueued_job(CatalogWallets::RefreshJob)
        .and not_change { contract.reload.awaiting_wallet_refresh }
    end
  end

  it "flags the contract and enqueues its refresh once the transaction commits" do
    ApplicationRecord.transaction do
      result

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
      expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
    end

    expect(contract.reload.awaiting_wallet_refresh).to be(true)
    expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(contract, wallet_ids: [wallet.id]).once
  end

  it "leaves the top-up threshold check to the refresh" do
    result

    expect(CatalogWallets::ThresholdTopUpService).not_to have_received(:call)
  end

  it "keeps the contract's updated_at and adds no version", versioning: true do
    expect { result }.not_to change { [contract.reload.updated_at, contract.versions.count] }
  end

  context "when the contract is already flagged" do
    let(:contract) { create(:contract, organization:, customer:, awaiting_wallet_refresh: true) }

    it "keeps the flag and enqueues its refresh again" do
      expect { result }.to have_enqueued_job(CatalogWallets::RefreshJob).with(contract, wallet_ids: [wallet.id])

      expect(contract.reload.awaiting_wallet_refresh).to be(true)
    end
  end

  context "when the catalog_wallets flag is off" do
    let(:feature_flags) { %w[product_catalog] }

    it "debits the wallet" do
      expect(result).to be_success
      expect(wallet.reload.balance_cents).to eq(15_000 - 10_000)
    end

    it_behaves_like "a debit that flags nothing"
  end

  context "with a void" do
    let(:consumptions) { [{inbound_transaction: newer_entry, credit_amount_cents: 4_000}] }
    let(:invoice) { nil }
    let(:reason) { "void" }

    it_behaves_like "an outbound transaction webhook", 15_000 - 4_000

    it "takes the credit out of the entry" do
      expect(result).to be_success
      expect(result.wallet_transaction).to have_attributes(reason: "void", invoice_id: nil, credit_amount_cents: 4_000)
      expect(result.wallet_transaction.fundings.sole).to have_attributes(inbound_transaction_id: newer_entry.id, fee_id: nil, credit_amount_cents: 4_000)
      expect(newer_entry.reload.remaining_credit_amount_cents).to eq(10_000 - 4_000)
      expect(wallet.reload.balance_cents).to eq(15_000 - 4_000)
    end

    it "flags the contract and enqueues its refresh after commit" do
      expect { result }.to have_enqueued_job_after_commit(CatalogWallets::RefreshJob).with(contract, wallet_ids: [wallet.id])

      expect(contract.reload.awaiting_wallet_refresh).to be(true)
    end

    context "with a request digest and no external id" do
      let(:request_digest) { Digest::SHA256.hexdigest("void 4000") }

      it "raises" do
        expect { result }.to raise_error(ArgumentError, /request digest/)
      end
    end

    context "with an external id" do
      let(:external_id) { "void-1" }
      let(:request_digest) { Digest::SHA256.hexdigest("void 4000") }

      it "stores the external id and the request digest on the outbound entry" do
        expect(result).to be_success
        expect(result.replayed).to be(false)
        expect(result.wallet_transaction.reload).to have_attributes(external_id: "void-1", request_digest:)
      end

      context "when a void with that external id is already written from other rows" do
        let(:first_void) do
          described_class.call!(
            wallet: CatalogWallet.find(wallet.id),
            reason:,
            external_id:,
            request_digest: Digest::SHA256.hexdigest("void 4000"),
            consumptions: [
              {inbound_transaction: CatalogWalletTransaction.find(older_entry.id), credit_amount_cents: 3_000},
              {inbound_transaction: CatalogWalletTransaction.find(newer_entry.id), credit_amount_cents: 1_000}
            ]
          ).wallet_transaction
        end

        before { first_void }

        it "does not send another creation event" do
          expect { result }.not_to have_enqueued_job(SendWebhookJob)
        end

        it "returns the first void and writes nothing" do
          expect { result }.not_to change {
            [
              wallet.reload.balance_cents,
              older_entry.reload.remaining_credit_amount_cents,
              newer_entry.reload.remaining_credit_amount_cents,
              CatalogWalletTransaction.outbound.count,
              CatalogWalletConsumption.count
            ]
          }

          expect(result).to be_success
          expect(result.replayed).to be(true)
          expect(result.wallet_transaction).to eq(first_void)
        end

        it_behaves_like "a debit that flags nothing"

        context "with another request digest" do
          let(:request_digest) { Digest::SHA256.hexdigest("void 2000") }

          it "fails on the external id and writes nothing" do
            expect { result }.not_to change {
              [wallet.reload.balance_cents, newer_entry.reload.remaining_credit_amount_cents, CatalogWalletTransaction.outbound.count]
            }

            expect(result.error).to be_a(BaseService::ValidationFailure)
            expect(result.error.messages).to eq({external_id: ["value_already_exists"]})
          end

          it_behaves_like "a debit that flags nothing"
        end
      end

      context "without a request digest" do
        let(:request_digest) { nil }

        it "raises" do
          expect { result }.to raise_error(ArgumentError, /request digest/)
        end
      end

      context "when the request digest is not a SHA-256 hex digest" do
        let(:request_digest) { "void 4000" }

        it "raises" do
          expect { result }.to raise_error(ArgumentError, /SHA-256/)
        end
      end

      context "when another kind of entry of the wallet has that external id" do
        before { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, external_id:, request_digest:) }

        it "fails on the external id and writes nothing" do
          expect { result }.not_to change {
            [wallet.reload.balance_cents, newer_entry.reload.remaining_credit_amount_cents, CatalogWalletTransaction.outbound.count]
          }

          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq({external_id: ["value_already_exists"]})
        end

        it_behaves_like "a debit that flags nothing"
      end

      context "when an entry of another wallet has that external id" do
        before { create(:catalog_wallet_transaction, organization:, external_id:) }

        it "takes the credit out of the entry" do
          expect(result).to be_success
          expect(result.replayed).to be(false)
          expect(wallet.reload.balance_cents).to eq(15_000 - 4_000)
        end
      end

      context "when the external id is blank" do
        let(:external_id) { "" }

        it "raises" do
          expect { result }.to raise_error(ArgumentError, /external id/)
        end
      end
    end
  end

  context "when the wallet already paid the invoice" do
    let(:consumptions) { [{inbound_transaction: older_entry, fee: first_fee, credit_amount_cents: 1_000}] }
    let(:first_debit) do
      described_class.call!(
        wallet: CatalogWallet.find(wallet.id),
        reason:,
        invoice:,
        consumptions: [{inbound_transaction: CatalogWalletTransaction.find(older_entry.id), fee: first_fee, credit_amount_cents: 1_000}]
      ).wallet_transaction
    end

    before { first_debit }

    it "does not send another creation event" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
    end

    it "returns the first debit and writes nothing" do
      expect { result }.not_to change {
        [
          wallet.reload.balance_cents,
          older_entry.reload.remaining_credit_amount_cents,
          CatalogWalletTransaction.outbound.count,
          CatalogWalletConsumption.count
        ]
      }

      expect(result).to be_success
      expect(result.replayed).to be(true)
      expect(result.wallet_transaction).to eq(first_debit)
    end

    it_behaves_like "a debit that flags nothing"
  end

  context "when another wallet of the customer paid the invoice" do
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 1_000) }
    let(:other_entry) { create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet, credit_amount_cents: 1_000) }

    before do
      described_class.call!(
        wallet: other_wallet,
        reason:,
        invoice:,
        consumptions: [{inbound_transaction: other_entry, fee: first_fee, credit_amount_cents: 1_000}]
      )
    end

    it "debits this wallet too" do
      expect(result).to be_success
      expect(wallet.reload.balance_cents).to eq(15_000 - 10_000)
    end
  end

  shared_examples "a refused debit" do
    it "changes nothing" do
      expect { result }.not_to change {
        [
          wallet.reload.balance_cents,
          older_entry.reload.remaining_credit_amount_cents,
          newer_entry.reload.remaining_credit_amount_cents,
          CatalogWalletTransaction.outbound.count,
          CatalogWalletConsumption.count
        ]
      }

      expect(result).not_to be_success
    end

    it_behaves_like "a debit that flags nothing"
  end

  context "when the rows ask an entry for more than it has left" do
    let(:consumptions) do
      [
        {inbound_transaction: newer_entry, fee: first_fee, credit_amount_cents: 8_000},
        {inbound_transaction: newer_entry, fee: second_fee, credit_amount_cents: 3_000}
      ]
    end

    it_behaves_like "a refused debit"

    it "fails on the credit amount" do
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq({credit_amount: ["exceeds_remaining_credit"]})
    end
  end

  context "when the entry lost credit since it was loaded" do
    before do
      described_class.call!(
        wallet: CatalogWallet.find(wallet.id),
        reason: "void",
        consumptions: [{inbound_transaction: CatalogWalletTransaction.find(newer_entry.id), credit_amount_cents: 6_000}]
      )
    end

    it_behaves_like "a refused debit"
  end

  context "when the wallet's balance moved since it was loaded" do
    let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 19_000) }
    let(:other_entry) { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 4_000) }

    before do
      described_class.call!(
        wallet: CatalogWallet.find(wallet.id),
        reason: "void",
        consumptions: [{inbound_transaction: other_entry, credit_amount_cents: 4_000}]
      )
    end

    it "debits the current balance" do
      expect(result).to be_success
      expect(wallet.reload.balance_cents).to eq(19_000 - 4_000 - 10_000) # balance before - earlier void - this debit
    end
  end

  {pending: :pending, failed: :failed, outbound: :invoice_application}.each do |state, trait|
    context "when an entry is #{state}" do
      let(:newer_entry) { create(:catalog_wallet_transaction, trait, organization:, catalog_wallet: wallet, credit_amount_cents: 10_000) }

      it_behaves_like "a refused debit"

      it "fails with a forbidden error" do
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("wallet_transaction_not_spendable")
      end
    end
  end

  context "when an entry belongs to another wallet" do
    let(:newer_entry) { create(:catalog_wallet_transaction, organization:, credit_amount_cents: 10_000) }

    it_behaves_like "a refused debit"

    it "fails with a forbidden error" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("wallet_transaction_not_spendable")
    end
  end

  context "when the reason is not a debit" do
    let(:reason) { "top_up" }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "without any row" do
    let(:consumptions) { [] }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when a row names no entry" do
    let(:consumptions) { [{fee: first_fee, credit_amount_cents: 1_000}] }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when a fee is on another invoice" do
    let(:second_fee) { create(:fee, invoice: create(:invoice, organization:, customer:)) }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when the invoice is another customer's" do
    let(:invoice) { create(:invoice, organization:, customer: create(:customer, organization:)) }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when the invoice is in another currency than the wallet" do
    let(:invoice) { create(:invoice, organization:, customer:, currency: "USD") }

    it "raises" do
      expect { result }.to raise_error(ArgumentError, /currency/)
    end
  end

  context "when an invoice application has an external id" do
    let(:external_id) { "application-1" }

    it "raises" do
      expect { result }.to raise_error(ArgumentError, /external id/)
    end
  end

  context "when a void names an invoice" do
    let(:reason) { "void" }
    let(:consumptions) { [{inbound_transaction: newer_entry, credit_amount_cents: 4_000}] }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when a void row names a fee" do
    let(:reason) { "void" }
    let(:invoice) { nil }
    let(:consumptions) do
      [{inbound_transaction: newer_entry, fee: create(:fee, invoice: create(:invoice, organization:, customer:)), credit_amount_cents: 4_000}]
    end

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when a row has no positive amount" do
    let(:consumptions) { [{inbound_transaction: newer_entry, fee: first_fee, credit_amount_cents: 0}] }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when two rows name the same entry and fee" do
    let(:consumptions) do
      [
        {inbound_transaction: newer_entry, fee: first_fee, credit_amount_cents: 2_000},
        {inbound_transaction: newer_entry, fee: first_fee, credit_amount_cents: 3_000}
      ]
    end

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when an invoice application has no invoice" do
    let(:invoice) { nil }
    let(:first_fee) { nil }
    let(:second_fee) { nil }

    it "raises" do
      expect { result }.to raise_error(ArgumentError)
    end
  end

  context "when the caller already holds the customer's wallet lock" do
    subject(:result) do
      Customers::LockService.call(customer:, scope: :catalog_wallet, timeout_seconds: 0) do
        described_class.call(wallet:, reason:, consumptions:, invoice:, external_id:, request_digest:)
      end.value
    end

    before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

    it "debits without waiting" do
      expect(result).to be_success
      expect(wallet.reload.balance_cents).to eq(15_000 - 10_000)
    end
  end

  context "when the customer's wallet lock is held" do
    before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

    around do |test|
      with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 2.seconds) do
        test.run
      end
    end

    it "raises a lock error" do
      expect { result }.to raise_error(BaseLockService::FailedToAcquireLock)
      expect(wallet.reload.balance_cents).to eq(15_000)
    end
  end

  context "with two debits on one entry at the same time", transaction: false do
    subject(:outcomes) do
      wallet_id = wallet.id
      entry_id = newer_entry.id

      with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 1.second) do
        Array.new(2) do
          race do
            described_class.call(
              wallet: CatalogWallet.find(wallet_id),
              reason: "void",
              consumptions: [{inbound_transaction: CatalogWalletTransaction.find(entry_id), credit_amount_cents: 6_000}]
            )
          end
        end.map(&:value)
      end
    end

    let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 10_000) }

    it "lets one through" do
      expect(outcomes.map(&:success?)).to match_array([true, false])
      expect(newer_entry.reload.remaining_credit_amount_cents).to eq(10_000 - 6_000)
      expect(wallet.reload.balance_cents).to eq(10_000 - 6_000)
    end
  end

  context "with two applications of one invoice at the same time", transaction: false do
    subject(:outcomes) do
      wallet_id = wallet.id
      entry_id = older_entry.id
      invoice_id = invoice.id
      fee_id = first_fee.id

      with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 1.second) do
        Array.new(2) do
          race do
            described_class.call(
              wallet: CatalogWallet.find(wallet_id),
              reason: "invoice_application",
              invoice: Invoice.find(invoice_id),
              consumptions: [
                {inbound_transaction: CatalogWalletTransaction.find(entry_id), fee: Fee.find(fee_id), credit_amount_cents: 1_000}
              ]
            )
          end
        end.map(&:value)
      end
    end

    it "writes one debit" do
      expect(outcomes.map(&:success?)).to eq([true, true])
      expect(outcomes.map(&:replayed)).to match_array([false, true])
      expect(wallet.transactions.outbound.count).to eq(1)
      expect(older_entry.reload.remaining_credit_amount_cents).to eq(5_000 - 1_000)
      expect(wallet.reload.balance_cents).to eq(15_000 - 1_000)
    end
  end

  context "with operations on two contracts of one customer", transaction: false do
    subject(:outcomes) do
      pending_entry_id = pending_entry.id
      wallet_id = wallet.id
      entry_id = newer_entry.id
      lock_held = Concurrent::CountDownLatch.new

      settle_side = race do
        ApplicationRecord.transaction do
          CatalogWallets::Ledger::SettleService.call!(wallet_transaction: CatalogWalletTransaction.find(pending_entry_id))
          lock_held.count_down
          sleep(0.5)
          Thread.current[:committing_at] = Time.current
        end
      end
      raise "the settle never took the lock" unless lock_held.wait(5)

      debit_side = race do
        described_class.call(
          wallet: CatalogWallet.find(wallet_id),
          reason: "void",
          consumptions: [{inbound_transaction: CatalogWalletTransaction.find(entry_id), credit_amount_cents: 6_000}]
        )
      end

      [settle_side.tap(&:join)[:committing_at], debit_side.value]
    end

    let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 10_000) }
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:) }
    let(:pending_entry) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: other_wallet, credit_amount_cents: 3_000)
    end

    it "runs them one after the other" do
      settle_committing_at, debit = outcomes

      expect(debit).to be_success
      expect(debit.wallet_transaction.created_at).to be > settle_committing_at
      expect(other_wallet.reload.balance_cents).to eq(3_000)
      expect(wallet.reload.balance_cents).to eq(10_000 - 6_000)
    end
  end
end
