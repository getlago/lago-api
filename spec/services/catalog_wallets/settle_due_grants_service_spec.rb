# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SettleDueGrantsService do
  subject(:result) { described_class.call(catalog_wallet:, timestamp:) }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:contract_traits) { [] }
  let(:contract_attributes) { {} }
  let(:contract) do
    create(:contract, *contract_traits, organization:, customer:, started_at: Time.utc(2026, 1, 1), **contract_attributes)
  end
  let(:product) { create(:product, organization:) }
  let(:rate_card) { create(:rate_card, organization:, product:) }
  let(:effective_date) { Date.new(2026, 1, 1) }
  let(:billing_anchor_date) { Date.new(2026, 1, 1) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, billing_anchor_date:)
  end
  let(:rates) { [{effective_from: Time.utc(2026, 1, 1)}] }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
  let(:timestamp) { Time.utc(2026, 4, 15) }
  let(:next_grant_at) { Time.utc(2026, 1, 1) }
  let(:billing_cycles) { nil }
  let(:credit_allocation) do
    create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, credit_amount_cents: 10_000,
      priority: 10, next_grant_at:, billing_cycles:)
  end

  def grant(source_cycle_started_at, *traits)
    create(:catalog_wallet_transaction, :billing_cycle_grant, *traits, organization:, catalog_wallet:,
      credit_allocation:, source_cycle_started_at:)
  end

  def monthly_starts(*months)
    months.map { Time.utc(2026, it, 1) }
  end

  around { |example| travel_to(Time.utc(2026, 4, 15)) { example.run } }

  before do
    contract_rate_card
    rates.each { create(:rate_card_rate, organization:, rate_card:, **it) }
    credit_allocation
  end

  it "grants every due cycle oldest first" do
    expect(result).to be_success
    expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 3, 4))
    expect(result.wallet_transactions).to all(have_attributes(
      direction: "inbound",
      status: "settled",
      reason: "credit_allocation",
      allocation_type: "billing_cycle",
      credit_allocation:,
      credit_amount_cents: 10_000,
      remaining_credit_amount_cents: 10_000,
      purchase_amount_cents: 0,
      priority: 10,
      invoice_requires_successful_payment: nil,
      settled_at: Time.utc(2026, 4, 15)
    ))
  end

  it "reports each missed cycle's settled entry and the balance after that grant" do
    perform_enqueued_jobs(only: SendWebhookJob) { result }

    updates, entries = organization.webhooks.partition { it.webhook_type == "contract_wallet.updated" }
    expect(entries.map { [it.webhook_type, it.object_id] }).to match_array(
      result.wallet_transactions.map { ["contract_wallet_transaction.created", it.id] }
    )
    expect(updates.map { it.payload.dig("contract_wallet", "balance_cents") }).to match_array([10_000, 20_000, 30_000, 40_000])
  end

  [[], ["contract_wallet.updated"], ["contract_wallet_transaction.created"], nil].each do |events|
    context "with endpoint event types #{events.inspect}" do
      before { organization.webhook_endpoints.sole.update!(event_types: events) }

      it "checks each subscription once across all four grants" do
        statements = capture_sql { result }

        expect(result.wallet_transactions.size).to eq(4)
        expect(statements.grep(/FROM "webhook_endpoints"/).size).to eq(2)
        expect(SendWebhookJob).to have_been_enqueued.exactly(4 * (events&.size || 2)).times
      end
    end
  end

  it "persists the granted entries" do
    result

    expect(CatalogWalletTransaction.where(credit_allocation:).order(:source_cycle_started_at).pluck(:source_cycle_started_at, :status))
      .to eq(monthly_starts(1, 2, 3, 4).map { [it, "settled"] })
  end

  it "credits the wallet once per granted cycle" do
    expect { result }.to change { catalog_wallet.reload.balance_cents }.by(40_000)
  end

  it "moves the credit allocation to its next cycle start" do
    result

    expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
  end

  it "creates no version of the credit allocation", versioning: true do
    expect { result }.not_to change { credit_allocation.versions.count }
  end

  it "locks the contract, then the customer, then the wallet" do
    statements = capture_sql { result }
    positions = [
      statements.index { it.match?(/FROM "contracts".*FOR SHARE/) },
      statements.index { it.match?(/pg_\w*advisory_xact_lock/) },
      statements.index { it.match?(/FROM "catalog_wallets".*FOR NO KEY UPDATE/) }
    ]

    expect(positions).to all(be_an(Integer))
    expect(positions).to eq(positions.sort)
  end

  context "with a timestamp at a cycle start" do
    let(:timestamp) { Time.utc(2026, 4, 1) }

    it "grants the cycle starting at the timestamp" do
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 3, 4))
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end

    context "with a credit allocation due at the timestamp" do
      let(:next_grant_at) { Time.utc(2026, 4, 1) }

      it "grants its cycle" do
        expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(4))
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      end
    end
  end

  context "with a timestamp one second before a cycle start" do
    let(:timestamp) { Time.utc(2026, 3, 31, 23, 59, 59) }

    it "does not grant the cycle" do
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 3))
      expect(credit_allocation.transactions.where(source_cycle_started_at: Time.utc(2026, 4, 1))).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end
  end

  context "with a customer ahead of UTC" do
    let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo") }
    let(:rates) { [{effective_from: Time.utc(2025, 12, 31, 15)}] }
    let(:next_grant_at) { Time.utc(2026, 2, 28, 15) }

    context "with a timestamp at the local cycle start" do
      let(:timestamp) { Time.utc(2026, 3, 31, 15) }

      it "grants the cycle" do
        expect(result.wallet_transactions.map(&:source_cycle_started_at))
          .to eq([Time.utc(2026, 2, 28, 15), Time.utc(2026, 3, 31, 15)])
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 30, 15))
      end
    end

    context "with a timestamp one second before the local cycle start" do
      let(:timestamp) { Time.utc(2026, 3, 31, 14, 59, 59) }

      it "does not grant the cycle" do
        expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq([Time.utc(2026, 2, 28, 15)])
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 31, 15))
      end
    end
  end

  context "with a short first cycle" do
    let(:effective_date) { Date.new(2026, 1, 15) }
    let(:billing_anchor_date) { Date.new(2026, 2, 1) }
    let(:next_grant_at) { Time.utc(2026, 1, 15) }

    it "grants the full amount for the short cycle" do
      expect(result.wallet_transactions.map { [it.source_cycle_started_at, it.credit_amount_cents] }).to eq(
        [Time.utc(2026, 1, 15), *monthly_starts(2, 3, 4)].map { [it, 10_000] }
      )
    end
  end

  context "with a rate change splitting a cycle" do
    let(:rates) { [{effective_from: Time.utc(2026, 1, 1)}, {effective_from: Time.utc(2026, 2, 10)}] }

    it "grants the split cycle once" do
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 3, 4))
    end
  end

  context "with a billing_cycles limit" do
    let(:billing_cycles) { 2 }

    it "grants up to the limit" do
      expect { result }.to change { catalog_wallet.reload.balance_cents }.by(20_000)

      expect(result).to be_success
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2))
    end

    it "passes the due cycles after the limit" do
      result

      expect(credit_allocation.transactions.where(source_cycle_started_at: monthly_starts(3, 4))).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end

    context "with a failed entry at the first cycle start" do
      before { grant(Time.utc(2026, 1, 1), :failed) }

      it "does not count it toward the limit" do
        expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(2, 3))
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      end
    end

    context "with the limit raised after cycles were passed" do
      let(:billing_cycles) { 4 }
      let(:next_grant_at) { Time.utc(2026, 5, 1) }
      let(:timestamp) { Time.utc(2026, 5, 15) }

      before do
        [1, 2].each { grant(Time.utc(2026, it, 1)) }
      end

      it "grants from the stored date only" do
        expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(5))
        expect(credit_allocation.transactions.where(source_cycle_started_at: monthly_starts(3, 4))).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 6, 1))
      end
    end
  end

  context "with a first rate starting mid-cycle" do
    let(:rates) { [{effective_from: Time.utc(2026, 1, 15)}] }

    it "grants from the next cycle start" do
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(2, 3, 4))
      expect(credit_allocation.transactions.where(source_cycle_started_at: [Time.utc(2026, 1, 1), Time.utc(2026, 1, 15)]))
        .to be_empty
    end
  end

  context "when settled twice at the same timestamp" do
    before { described_class.call(catalog_wallet: CatalogWallet.find(catalog_wallet.id), timestamp:) }

    it "does not send any more events" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
    end

    it "grants nothing more" do
      expect { result }.not_to change { [CatalogWalletTransaction.count, catalog_wallet.reload.balance_cents] }

      expect(result).to be_success
      expect(result.wallet_transactions).to be_empty
    end
  end

  context "with a failed entry at a due cycle start" do
    before { grant(Time.utc(2026, 3, 1), :failed) }

    it "steps over the cycle start" do
      expect(result).to be_success
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 4))
      expect(credit_allocation.transactions.where(source_cycle_started_at: Time.utc(2026, 3, 1)).pluck(:status))
        .to eq(["failed"])
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end

    context "with the failed entry at the stored date" do
      let(:next_grant_at) { Time.utc(2026, 3, 1) }

      before do
        [1, 2].each { grant(Time.utc(2026, it, 1)) }
      end

      it "steps over the stored date" do
        expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(4))
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      end
    end
  end

  context "with a credit allocation due later" do
    let(:untouched_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:,
        next_grant_at: Time.utc(2026, 5, 1))
    end

    before do
      untouched_credit_allocation
      allow(CatalogWalletCreditAllocations::RecomputeNextGrantAtService).to receive(:call!).and_call_original
    end

    it "leaves it untouched" do
      result

      expect(CatalogWalletCreditAllocations::RecomputeNextGrantAtService)
        .not_to have_received(:call!).with(hash_including(credit_allocation: untouched_credit_allocation))
      expect(untouched_credit_allocation.transactions).to be_empty
      expect(untouched_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end
  end

  context "with a credit allocation due one second after the timestamp" do
    let(:untouched_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:,
        next_grant_at: Time.utc(2026, 4, 15, 0, 0, 1))
    end

    before { untouched_credit_allocation }

    it "leaves it untouched" do
      result

      expect(untouched_credit_allocation.transactions).to be_empty
      expect(untouched_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 15, 0, 0, 1))
    end
  end

  context "with a second due credit allocation" do
    let(:second_next_grant_at) { Time.utc(2026, 3, 1) }
    let(:second_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, credit_amount_cents: 5_000,
        priority: 20, next_grant_at: second_next_grant_at, billing_cycles: 1)
    end

    before { second_credit_allocation }

    it "settles each credit allocation on its own" do
      expect { result }.to change { catalog_wallet.reload.balance_cents }.by(45_000)

      expect(result).to be_success
      expect(result.wallet_transactions.map { [it.credit_allocation, it.source_cycle_started_at, it.credit_amount_cents, it.priority] })
        .to eq([
          *monthly_starts(1, 2, 3, 4).map { [credit_allocation, it, 10_000, 10] },
          [second_credit_allocation, Time.utc(2026, 3, 1), 5_000, 20]
        ])
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      expect(second_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end

    context "with the second credit allocation due before the first" do
      let(:next_grant_at) { Time.utc(2026, 3, 1) }
      let(:second_next_grant_at) { Time.utc(2026, 1, 1) }

      it "settles the credit allocation due first before the other" do
        expect(result).to be_success
        expect(result.wallet_transactions.map { [it.credit_allocation, it.source_cycle_started_at] })
          .to eq([
            [second_credit_allocation, Time.utc(2026, 1, 1)],
            *monthly_starts(3, 4).map { [credit_allocation, it] }
          ])
      end
    end

    context "with both credit allocations due on the same date" do
      let(:second_next_grant_at) { Time.utc(2026, 1, 1) }
      let(:credit_allocation) do
        create(:catalog_wallet_credit_allocation, id: "00000000-0000-0000-0000-000000000002", catalog_wallet:,
          organization:, product:, credit_amount_cents: 10_000, priority: 10, next_grant_at:, billing_cycles:)
      end
      let(:second_credit_allocation) do
        create(:catalog_wallet_credit_allocation, id: "00000000-0000-0000-0000-000000000001", catalog_wallet:,
          organization:, product:, credit_amount_cents: 5_000, priority: 20, next_grant_at: second_next_grant_at,
          billing_cycles: 1)
      end

      it "settles them in id order" do
        expect(result).to be_success
        expect(result.wallet_transactions.map { [it.credit_allocation, it.source_cycle_started_at] })
          .to eq([
            [second_credit_allocation, Time.utc(2026, 1, 1)],
            *monthly_starts(1, 2, 3, 4).map { [credit_allocation, it] }
          ])
      end
    end
  end

  context "with a credit allocation without next grant date" do
    let(:untouched_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, next_grant_at: nil)
    end

    before { untouched_credit_allocation }

    it "leaves it untouched" do
      result

      expect(untouched_credit_allocation.transactions).to be_empty
      expect(untouched_credit_allocation.reload.next_grant_at).to be_nil
    end
  end

  context "with a due ongoing_balance credit allocation" do
    let(:untouched_credit_allocation) do
      create(:catalog_wallet_credit_allocation, :ongoing_balance, catalog_wallet:, organization:,
        next_grant_at: Time.utc(2026, 1, 1))
    end

    before { untouched_credit_allocation }

    it "leaves it untouched" do
      result

      expect(untouched_credit_allocation.transactions).to be_empty
      expect(untouched_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end
  end

  context "with a due discarded credit allocation" do
    let(:untouched_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:,
        next_grant_at: Time.utc(2026, 1, 1), deleted_at: Time.utc(2026, 3, 1))
    end

    before { untouched_credit_allocation }

    it "leaves it untouched" do
      result

      expect(untouched_credit_allocation.transactions).to be_empty
      expect(untouched_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end
  end

  context "with a due credit allocation of another wallet of the contract" do
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:untouched_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet: other_wallet, organization:, product:,
        next_grant_at: Time.utc(2026, 1, 1))
    end

    before { untouched_credit_allocation }

    it "leaves it untouched" do
      expect { result }.not_to change { other_wallet.reload.balance_cents }

      expect(untouched_credit_allocation.transactions).to be_empty
      expect(untouched_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end
  end

  context "when the contract is terminated" do
    let(:contract_traits) { [:terminated] }
    let(:contract_attributes) { {terminated_at: Time.utc(2026, 4, 10)} }

    it "grants the cycles started before the termination" do
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 3, 4))
      expect(credit_allocation.reload.next_grant_at).to be_nil
    end
  end

  context "when the contract ends after the timestamp's last cycle" do
    let(:contract_attributes) { {ended_at: Time.utc(2026, 5, 10)} }
    let(:timestamp) { Time.utc(2026, 5, 20) }

    it "grants no entry at the contract end" do
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 3, 4, 5))
      expect(credit_allocation.transactions.where(source_cycle_started_at: Time.utc(2026, 5, 10))).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 10))
    end
  end

  context "when the contract ends at a cycle start" do
    let(:contract_attributes) { {ended_at: Time.utc(2026, 5, 1)} }
    let(:timestamp) { Time.utc(2026, 5, 20) }

    it "grants no entry at the contract end" do
      expect(result.wallet_transactions.map(&:source_cycle_started_at)).to eq(monthly_starts(1, 2, 3, 4))
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end
  end

  context "when the contract ended in the past" do
    let(:contract_attributes) { {ended_at: Time.utc(2026, 3, 10)} }
    let(:next_grant_at) { Time.utc(2026, 3, 10) }

    before do
      [1, 2, 3].each { grant(Time.utc(2026, it, 1)) }
    end

    it "clears the date without granting" do
      expect { result }.not_to change(CatalogWalletTransaction, :count)

      expect(result).to be_success
      expect(credit_allocation.reload.next_grant_at).to be_nil
    end
  end

  context "with a second due credit allocation whose settle fails" do
    let(:second_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:,
        next_grant_at: Time.utc(2026, 2, 1))
    end
    let(:settle_error) { ActiveRecord::RecordInvalid.new(CatalogWalletTransaction.new.tap(&:validate)) }

    before do
      second_credit_allocation

      allow(CatalogWallets::Ledger::SettleService).to receive(:call!).and_wrap_original do |original, wallet_transaction:, **options|
        if wallet_transaction.credit_allocation_id == second_credit_allocation.id
          raise settle_error
        else
          original.call(wallet_transaction:, **options)
        end
      end
    end

    it "rolls back every credit allocation of the wallet" do
      expect { result }.to not_change { catalog_wallet.reload.balance_cents }.and not_have_enqueued_job(SendWebhookJob)

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
      expect(second_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
    end

    context "with a settle failure result" do
      let(:settle_failure) { BaseService::Result.new.service_failure!(code: "boom", message: "boom") }
      let(:settle_error) { BaseService::FailedResult.new(settle_failure, "boom") }

      it "rolls back every credit allocation of the wallet" do
        expect { result }.not_to change { catalog_wallet.reload.balance_cents }

        expect(result).not_to be_success
        expect(result.error).to eq(settle_failure.error)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
        expect(second_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
      end
    end

    context "when called inside the caller's transaction" do
      subject(:result) { ApplicationRecord.transaction { described_class.call(catalog_wallet:, timestamp:) } }

      it "rolls back every credit allocation of the wallet" do
        expect { result }.not_to change { catalog_wallet.reload.balance_cents }

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
        expect(second_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
      end
    end
  end

  context "with an invalid billing schedule" do
    let(:broken_override) do
      build(:rate_override, organization:, billing_interval_unit: "week", billing_interval_count: 0)
        .tap { it.save!(validate: false) }
    end

    before do
      create(:rate_phase, organization:, plan_rate_card: nil, contract_rate_card:, position: 1, code: "broken",
        billing_interval_cycle_count: 2, rate_override: broken_override)
    end

    it "fails without granting" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("invalid_billing_schedule")
      expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end
  end

  context "when the customer's wallet lock is held" do
    before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

    around do |test|
      with_advisory_lock("customer-#{catalog_wallet.customer_id}-catalog_wallet", lock_released_after: 2.seconds) do
        test.run
      end
    end

    it "fails with a lock error" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
      expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end
  end
end
